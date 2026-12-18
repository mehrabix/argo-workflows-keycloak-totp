#!/usr/bin/env python3
"""End-to-end live verification of Keycloak SSO + mandatory TOTP for Argo.

Requires both local port-forwards to be running:
  kubectl -n keycloak port-forward --address 127.0.0.1 svc/keycloak 30080:8080
  kubectl -n argo port-forward --address 127.0.0.1 svc/argo-workflows-server 2746:2746

Credentials are supplied through environment variables by verify-totp.sh and
are never written to disk or printed by this script.
"""

import base64
import hashlib
import hmac
import html
import http.client
import json
import os
import re
import struct
import sys
import time
import urllib.parse
from html.parser import HTMLParser

ARGO_URL = os.environ.get("ARGO_URL", "http://localhost:2746").rstrip("/")
USERNAME = os.environ.get("ARGO_TEST_USERNAME", "")
PASSWORD = os.environ.get("ARGO_TEST_PASSWORD", "")
KEYCLOAK_CONNECT_HOST = os.environ.get("KEYCLOAK_CONNECT_HOST", "127.0.0.1")
ARGO_CONNECT_HOST = os.environ.get("ARGO_CONNECT_HOST", "127.0.0.1")
TIMEOUT = 30


class CookieJar:
    """Minimal cookie jar that also returns cookies marked Secure over HTTP.

    Keycloak 26.8.3 treats *.localhost as a secure context and marks its cookies
    Secure even when served over HTTP. Browsers accept that for localhost, while
    strict HTTP cookie jars (curl, requests) do not send those cookies back over
    plain HTTP. This jar emulates the browser behavior for local verification.
    """

    def __init__(self):
        self._cookies = {}

    def update(self, host, headers):
        for key, value in headers:
            if key.lower() != "set-cookie":
                continue
            first = value.split(";", 1)[0]
            if "=" not in first:
                continue
            name, cookie_value = first.split("=", 1)
            name = name.strip()
            cookie_value = cookie_value.strip()
            if len(cookie_value) >= 2 and cookie_value[0] == '"' and cookie_value[-1] == '"':
                cookie_value = cookie_value[1:-1]
            attrs = value.lower()
            delete = cookie_value == ""
            match = re.search(r"max-age=(-?\d+)", attrs)
            if match and int(match.group(1)) <= 0:
                delete = True
            if delete:
                self._cookies.get(host, {}).pop(name, None)
            else:
                self._cookies.setdefault(host, {})[name] = cookie_value

    def get(self, host, name):
        return self._cookies.get(host, {}).get(name)

    def header(self, host):
        cookies = self._cookies.get(host, {})
        return "; ".join(f"{name}={value}" for name, value in cookies.items())


class Response:
    def __init__(self, url, method, status, headers, body):
        self.url = url
        self.method = method
        self.status = status
        self.headers = headers
        self.body = body

    def header(self, name):
        for key, value in self.headers:
            if key.lower() == name.lower():
                return value
        return None

    @property
    def text(self):
        return self.body.decode("utf-8", "replace")


class PageParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.forms = []
        self.images = []
        self._form = None

    def handle_starttag(self, tag, attrs):
        attrs = {key: (value if value is not None else "") for key, value in attrs}
        if tag == "form":
            self._form = {
                "action": html.unescape(attrs.get("action", "")),
                "method": attrs.get("method", "get").lower(),
                "id": attrs.get("id", ""),
                "inputs": {},
            }
            self.forms.append(self._form)
        elif tag == "input" and self._form is not None:
            name = attrs.get("name")
            if name:
                self._form["inputs"][name] = html.unescape(attrs.get("value", ""))
        elif tag == "img":
            self.images.append(attrs)

    def handle_endtag(self, tag):
        if tag == "form":
            self._form = None


def page_of(response):
    parser = PageParser()
    parser.feed(response.text)
    return parser


def connect_host(host):
    if host in ("keycloak.localhost", "localhost", "127.0.0.1"):
        if host == "keycloak.localhost":
            return KEYCLOAK_CONNECT_HOST
        return ARGO_CONNECT_HOST
    return host


def raw_request(method, url, headers=None, body=None, jar=None):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "http":
        raise RuntimeError(f"only http is supported in this local test: {url}")
    host = parts.hostname
    port = parts.port or 80
    path = parts.path or "/"
    if parts.query:
        path += "?" + parts.query

    request_headers = {
        "Host": host if port == 80 else f"{host}:{port}",
        "User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 Chrome/126 Safari/537.36",
        "Accept": "text/html,application/json;q=0.9,*/*;q=0.8",
        "Connection": "close",
    }
    if headers:
        request_headers.update(headers)
    if jar:
        cookie_header = jar.header(host)
        if cookie_header:
            request_headers["Cookie"] = cookie_header
    if body is not None:
        if isinstance(body, str):
            body = body.encode("utf-8")
        if not any(key.lower() == "content-type" for key in request_headers):
            request_headers["Content-Type"] = "application/x-www-form-urlencoded"

    connection = http.client.HTTPConnection(connect_host(host), port, timeout=TIMEOUT)
    try:
        connection.request(method, path, body=body, headers=request_headers)
        response = connection.getresponse()
        data = response.read()
        response_headers = response.getheaders()
        status = response.status
    except ConnectionRefusedError as exc:
        raise SystemExit(
            f"Connection refused for {url}.\n"
            "Start both port-forwards first:\n"
            "  kubectl -n keycloak port-forward --address 127.0.0.1 svc/keycloak 30080:8080\n"
            "  kubectl -n argo port-forward --address 127.0.0.1 svc/argo-workflows-server 2746:2746"
        ) from exc
    finally:
        connection.close()

    if jar:
        jar.update(host, response_headers)
    return Response(url, method, status, response_headers, data)


def request_follow(method, url, form=None, headers=None, jar=None, max_redirects=25):
    request_headers = dict(headers or {})
    body = None
    if form is not None:
        body = urllib.parse.urlencode(form)
        request_headers.setdefault("Content-Type", "application/x-www-form-urlencoded")

    current_method = method
    current_url = url
    history = []
    for _ in range(max_redirects + 1):
        response = raw_request(current_method, current_url, headers=request_headers, body=body, jar=jar)
        history.append(response)
        if response.status in (301, 302, 303, 307, 308):
            location = response.header("Location")
            if not location:
                break
            current_url = urllib.parse.urljoin(response.url, html.unescape(location))
            if response.status in (301, 302, 303) and current_method == "POST":
                current_method = "GET"
                body = None
                request_headers.pop("Content-Type", None)
            continue
        break
    return history


def find_form(page, predicate):
    for form in page.forms:
        if predicate(form):
            return form
    return None


def form_action(response, form):
    return urllib.parse.urljoin(response.url, form["action"])


def totp_code(secret, timestamp=None):
    """Generate the 6-digit TOTP Keycloak expects for a raw secret string.

    Keycloak stores the generated 20-character secret as raw bytes
    (TimeBasedOTP.generateTOTP(String) calls secretKey.getBytes()), so the HMAC
    key is the UTF-8 encoding of the string, not a base32-decoded value.
    """
    counter = int((timestamp if timestamp is not None else time.time()) // 30)
    msg = struct.pack(">Q", counter)
    digest = hmac.new(secret.encode("utf-8"), msg, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = (struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF) % 1000000
    return f"{code:06d}"


def start_login(jar):
    history = request_follow(
        "GET", f"{ARGO_URL}/oauth2/redirect?redirect=/workflows", jar=jar
    )
    response = history[-1]
    page = page_of(response)
    login_form = find_form(
        page, lambda form: "username" in form["inputs"] and "password" in form["inputs"]
    )
    if login_form is None:
        raise AssertionError(
            f"Keycloak login form not found (status={response.status}, url={response.url})"
        )
    data = dict(login_form["inputs"])
    data["username"] = USERNAME
    data["password"] = PASSWORD
    return request_follow(
        "POST", form_action(response, login_form), form=data, jar=jar
    )


def argo_auth_cookie(jar):
    host = urllib.parse.urlsplit(ARGO_URL).hostname
    return jar.get(host, "authorization")


def argo_api(path, authorization=None, use_cookie=False):
    headers = {"Accept": "application/json"}
    if authorization:
        if use_cookie:
            headers["Cookie"] = f"authorization={authorization}"
        else:
            headers["Authorization"] = authorization
    return raw_request("GET", f"{ARGO_URL}{path}", headers=headers)


def assert_api_access(authorization):
    userinfo = argo_api("/api/v1/userinfo", authorization)
    if userinfo.status != 200:
        raise AssertionError(
            f"/api/v1/userinfo failed: status={userinfo.status}, body={userinfo.text[:300]}"
        )
    claims = json.loads(userinfo.text)
    workflows = argo_api("/api/v1/workflows/argo", authorization)
    if workflows.status != 200:
        raise AssertionError(
            f"/api/v1/workflows/argo failed: status={workflows.status}, body={workflows.text[:300]}"
        )
    cookie_workflows = argo_api("/api/v1/workflows/argo", authorization, use_cookie=True)
    if cookie_workflows.status != 200:
        raise AssertionError(
            f"cookie-authenticated workflow list failed: status={cookie_workflows.status}"
        )
    unauthenticated = argo_api("/api/v1/workflows/argo")
    if unauthenticated.status != 401:
        raise AssertionError(
            f"unauthenticated API request should be 401, got {unauthenticated.status}"
        )
    return claims


def login_to_otp_challenge(jar):
    history = start_login(jar)
    response = history[-1]
    page = page_of(response)
    if find_form(page, lambda form: "totpSecret" in form["inputs"]):
        raise AssertionError("later login unexpectedly showed TOTP enrollment page")
    otp_form = find_form(page, lambda form: "otp" in form["inputs"])
    if otp_form is None:
        raise AssertionError(
            f"TOTP challenge form not found (status={response.status}, url={response.url})"
        )
    return response, page, otp_form


def submit_form(response, form, values, jar):
    data = dict(form["inputs"])
    data.update(values)
    return request_follow("POST", form_action(response, form), form=data, jar=jar)


def main():
    if not USERNAME or not PASSWORD:
        raise SystemExit("ARGO_TEST_USERNAME and ARGO_TEST_PASSWORD are required")

    # 1. First login: password -> QR enrollment page -> scan/generated code -> Argo.
    jar = CookieJar()
    history = start_login(jar)
    response = history[-1]
    page = page_of(response)
    setup_form = find_form(
        page, lambda form: "totpSecret" in form["inputs"] and "totp" in form["inputs"]
    )
    if setup_form is None:
        raise AssertionError(
            "first login did not show the CONFIGURE_TOTP QR enrollment page "
            f"(status={response.status}, url={response.url})"
        )
    secret = setup_form["inputs"]["totpSecret"]
    if not secret:
        raise AssertionError("TOTP enrollment page did not contain totpSecret")
    qr_images = [
        image
        for image in page.images
        if image.get("src", "").startswith("data:image/")
        or "qr" in (image.get("id", "") + image.get("class", "") + image.get("alt", "")).lower()
    ]
    if not qr_images:
        raise AssertionError("TOTP enrollment page did not contain a QR image")
    print("PASS: first login shows the QR enrollment page (CONFIGURE_TOTP)")
    print(f"PASS: QR code image present and otpauth secret received (secret not printed)")

    enrollment_code = totp_code(secret)
    history = submit_form(
        response,
        setup_form,
        {"totp": enrollment_code, "totpSecret": secret, "userLabel": "Argo test user"},
        jar,
    )
    authorization = argo_auth_cookie(jar)
    if not authorization or not authorization.startswith("Bearer v2:"):
        raise AssertionError(
            "completing TOTP enrollment did not return an Argo SSO authorization cookie"
        )
    callback_seen = any("oauth2/callback" in item.url and item.status == 302 for item in history)
    if not callback_seen:
        raise AssertionError("Argo OAuth2 callback redirect was not observed")
    claims = assert_api_access(authorization)
    subject = claims.get("preferredUsername") or claims.get("email") or claims.get("sub") or USERNAME
    print(f"PASS: enrollment accepted the generated 6-digit code and logged in as {subject}")
    print("PASS: Argo API accepts the SSO token (Authorization and Cookie) and rejects unauthenticated requests with 401")

    # 2. Later login: no code submitted must not authenticate.
    jar_missing = CookieJar()
    response, page, otp_form = login_to_otp_challenge(jar_missing)
    missing_history = submit_form(response, otp_form, {"otp": ""}, jar_missing)
    if argo_auth_cookie(jar_missing):
        raise AssertionError("login without a 6-digit code unexpectedly authenticated")
    if find_form(page_of(missing_history[-1]), lambda form: "otp" in form["inputs"]) is None:
        raise AssertionError("missing TOTP code did not return the OTP challenge page")
    print("PASS: later login requires a 6-digit TOTP code (missing code rejected)")

    # 3. Later login: wrong code must not authenticate.
    jar_wrong = CookieJar()
    response, page, otp_form = login_to_otp_challenge(jar_wrong)
    valid_now = totp_code(secret)
    wrong_code = "000000" if valid_now != "000000" else "111111"
    wrong_history = submit_form(response, otp_form, {"otp": wrong_code}, jar_wrong)
    if argo_auth_cookie(jar_wrong):
        raise AssertionError("login with an invalid TOTP code unexpectedly authenticated")
    wrong_page = page_of(wrong_history[-1])
    if find_form(wrong_page, lambda form: "otp" in form["inputs"]) is None:
        raise AssertionError("invalid TOTP code did not return the OTP challenge page")
    print("PASS: later login rejects a wrong 6-digit TOTP code")

    # 4. Later login: valid current code succeeds. Keycloak codes are
    # non-reusable, so wait for the next 30-second window after enrollment.
    jar_valid = CookieJar()
    response, page, otp_form = login_to_otp_challenge(jar_valid)
    for _ in range(45):
        if totp_code(secret) != enrollment_code:
            break
        time.sleep(1)
    else:
        raise SystemExit("TOTP code did not roll over to a new window")
    submit_form(response, otp_form, {"otp": totp_code(secret)}, jar_valid)
    authorization = argo_auth_cookie(jar_valid)
    if not authorization or not authorization.startswith("Bearer v2:"):
        raise AssertionError("valid TOTP code login did not return an Argo SSO authorization cookie")
    assert_api_access(authorization)
    print("PASS: later login with a valid current 6-digit TOTP code succeeds and accesses Argo API")


if __name__ == "__main__":
    main()
