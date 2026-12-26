"""Sign the lab's Entra users in, the way each VPN's client would.

validate.sh and warp_client.sh run this with the Playwright venv (.venv,
made by apply.sh). Entra's sign-in page is a JavaScript application, so it
cannot be driven with curl; a headless Chromium does what a person's
browser would. The password comes from SIGNIN_PASSWORD, never the command
line.

Two modes:

    saml   SIGNIN_PASSWORD=... SIGNIN_TOTP_FILE=... \\
               python -I signin.py saml UPN TENANT_ID

           What the AWS VPN Client does at connect time: send Entra a SAML
           AuthnRequest from urn:amazon:webservices:clientvpn and wait for
           the signed assertion to be posted to http://127.0.0.1:35001.
           Nothing listens there; the POST is read as it leaves the
           browser. Prints one JSON object:

             result     "assertion" or "error"
             name_id    the assertion's subject
             audience   who it is for
             member_of  the memberOf attribute's values (group object IDs)
             signed     whether the assertion carries a signature
             status     the SAML status code
             mfa        "enrolled", "code" or ""

    warp   SIGNIN_PASSWORD=... SIGNIN_TOTP_FILE=... \\
               python -I signin.py warp UPN TEAM_DOMAIN

           What a person does to enroll a WARP device: open
           https://TEAM_DOMAIN/warp and sign in. The last page hands the
           WARP client a com.cloudflare.warp:// link with a registration
           token; this prints {"result": "token", "url": ...} so
           warp_client.sh can give it to warp-cli. The token is a
           credential: the caller passes it straight on, never logs it.

MFA: with security defaults on (the default for a new tenant), Entra
makes every account register an MFA method at its first sign-in, with no
way to skip it. This script registers an authenticator app the way a
person would ("Set up a different authentication app", then "Can't scan
the QR code?" for the secret key), keeps the secret in SIGNIN_TOTP_FILE
(keys/, git-ignored), and from then on types the current 6-digit code
when Entra asks. Codes are computed here (RFC 6238); get_password.sh
prints the current one for a person.
"""

import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import struct
import sys
import time
import urllib.parse
import xml.etree.ElementTree as ET
import zlib
from urllib.parse import urlparse

from playwright.sync_api import Error as PlaywrightError
from playwright.sync_api import sync_playwright

# ==============================================================================
# ENTRA PAGE ELEMENTS
# ==============================================================================
# The ids Entra's sign-in pages have used for years; text where the newer
# My Sign-Ins registration pages have no stable ids.
# ==============================================================================

EMAIL = 'input[name="loginfmt"]'
PASSWORD = 'input[name="passwd"]'
OTC = 'input[name="otc"]'
OTC_SUBMIT = "#idSubmit_SAOTCC_Continue"
SUBMIT = "#idSIButton9"
KMSI_NO = "#idBtn_Back"
TIMEOUT_S = 150


# ==============================================================================
# TOTP (RFC 6238): 6 digits, 30-second steps, HMAC-SHA1
# ==============================================================================

def totp(secret, at=None):
    """Return the 6-digit code for a base32 secret.

    Args:
        secret: The base32 secret key Entra showed, spaces allowed.
        at: Unix time to compute for; now if None.

    Returns:
        str: The code, zero-padded to 6 digits.
    """
    clean = secret.replace(" ", "").upper()
    key = base64.b32decode(clean + "=" * (-len(clean) % 8))
    step = int(time.time() if at is None else at) // 30
    mac = hmac.new(key, struct.pack(">Q", step), hashlib.sha1).digest()
    offset = mac[-1] & 0x0F
    value = struct.unpack(">I", mac[offset:offset + 4])[0] & 0x7FFFFFFF
    return f"{value % 1000000:06d}"


def fresh_code(secret):
    """Return a code with at least 5 seconds left, waiting if needed."""
    if 30 - int(time.time()) % 30 < 5:
        time.sleep(6)
    return totp(secret)


# ==============================================================================
# PAGE HELPERS
# ==============================================================================

def _visible(page, selector):
    """Return True if selector matches a visible element right now."""
    try:
        return page.locator(selector).first.is_visible()
    except PlaywrightError:
        return False


def _text_visible(page, text):
    """Return True if an element with this text is visible right now."""
    try:
        loc = page.get_by_text(text, exact=False)
        return loc.count() > 0 and loc.first.is_visible()
    except PlaywrightError:
        return False


def _click_button(page, name):
    """Click the first button with this accessible name."""
    page.get_by_role("button", name=name).first.click()



def enroll(page, totp_file):
    """Register an authenticator app on Entra's My Sign-Ins pages.

    Walks the pages a person sees with a third-party app: different app
    -> Next -> Can't scan the QR code? -> read the secret key -> Next ->
    type a code -> Next -> Done. The secret is saved to totp_file (mode
    600) before the code is sent, so a later run can sign in even if this
    one stops.

    Args:
        page: The Playwright page, on the registration start page.
        totp_file: Where to keep the secret key.
    """
    page.get_by_text("Set up a different authentication app").first.click()
    page.wait_for_timeout(3000)
    _click_button(page, "Next")
    page.wait_for_timeout(4000)
    page.get_by_text("Can't scan the QR code?").first.click()
    page.wait_for_timeout(3000)
    found = re.search(r"Secret key:?\s*([A-Za-z2-7 ]{16,})",
                      page.inner_text("body"))
    if not found:
        raise RuntimeError("no secret key on the registration page")
    secret = found.group(1).strip().splitlines()[0]
    os.makedirs(os.path.dirname(totp_file) or ".", mode=0o700,
                exist_ok=True)
    old = os.umask(0o077)
    try:
        with open(totp_file, "w", encoding="ascii") as fh:
            fh.write(secret + "\n")
    finally:
        os.umask(old)
    _click_button(page, "Next")
    page.wait_for_timeout(3000)
    page.locator("input").first.fill(fresh_code(secret))
    _click_button(page, "Next")
    page.wait_for_timeout(5000)
    if _text_visible(page, "Authenticator app added"):
        _click_button(page, "Done")
    page.wait_for_timeout(3000)


# ==============================================================================
# THE SIGN-IN, UNTIL done() SAYS IT IS OVER
# ==============================================================================

def drive(page, upn, password, totp_file, done):
    """Answer Entra's pages until done(page) returns a result.

    Args:
        page: The Playwright page, already on its way to Entra.
        upn: The Entra account to sign in as.
        password: Its password.
        totp_file: The account's authenticator secret, existing or to be.
        done: Called on every pass; returns a dict to finish with, or
            None to keep going.

    Returns:
        dict: done()'s result plus password_asked and mfa, or an error.
    """
    state = {"password_asked": False, "mfa": ""}
    typed = {"email": False, "password": False}
    deadline = time.time() + TIMEOUT_S
    while time.time() < deadline:
        page.wait_for_timeout(1000)
        finished = done(page)
        if finished is not None:
            return {**finished, **state}
        host = urlparse(page.url).hostname or ""

        if host == "mysignins.microsoft.com":
            if _text_visible(page, "Set up a different authentication app"):
                enroll(page, totp_file)
                state["mfa"] = "enrolled"
            continue

        if not host.endswith("login.microsoftonline.com"):
            continue

        if _visible(page, OTC):
            if not os.path.exists(totp_file):
                return {"result": "error", **state,
                        "detail": "Entra wants a code, no secret file"}
            with open(totp_file, encoding="ascii") as fh:
                page.fill(OTC, fresh_code(fh.read().strip()))
            page.click(OTC_SUBMIT)
            state["mfa"] = state["mfa"] or "code"
            page.wait_for_timeout(3000)
            continue
        # Entra's sign-in is one page whose panels slide in and out: the
        # email and password fields both stay "visible", so each is
        # filled once per visit, email first.
        if _visible(page, EMAIL) and not typed["email"]:
            typed["email"] = True
            page.fill(EMAIL, upn)
            page.click(SUBMIT)
            page.wait_for_timeout(3000)
            continue
        if _visible(page, PASSWORD) and not typed["password"]:
            typed["password"] = True
            state["password_asked"] = True
            page.fill(PASSWORD, password)
            page.click(SUBMIT)
            page.wait_for_timeout(3000)
            continue
        # "Let's keep your account secure": on to the registration.
        if _text_visible(page, "keep your account secure"):
            _click_button(page, "Next")
            page.wait_for_timeout(5000)
            continue
        if _text_visible(page, "Stay signed in?"):
            page.click(KMSI_NO)
            continue
        if _text_visible(page, "Pick an account") and _text_visible(page, upn):
            page.get_by_text(upn, exact=False).first.click()
    return {"result": "error", **state,
            "detail": f"stopped at {page.url[:80]}"}




# ==============================================================================
# MODE "saml": THE AWS VPN CLIENT'S SIGN-IN
# ==============================================================================

ENTITY_ID = "urn:amazon:webservices:clientvpn"
ACS = "http://127.0.0.1:35001"
NS = {
    "saml": "urn:oasis:names:tc:SAML:2.0:assertion",
    "samlp": "urn:oasis:names:tc:SAML:2.0:protocol",
    "ds": "http://www.w3.org/2000/09/xmldsig#",
}


def authn_request():
    """Return an HTTP-Redirect binding SAMLRequest value (deflated, b64)."""
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    xml = (
        '<samlp:AuthnRequest xmlns:samlp="urn:oasis:names:tc:SAML:2.0:protocol"'
        ' xmlns:saml="urn:oasis:names:tc:SAML:2.0:assertion"'
        f' ID="_{secrets.token_hex(16)}" Version="2.0" IssueInstant="{now}"'
        f' AssertionConsumerServiceURL="{ACS}"'
        ' ProtocolBinding="urn:oasis:names:tc:SAML:2.0:bindings:HTTP-POST">'
        f"<saml:Issuer>{ENTITY_ID}</saml:Issuer></samlp:AuthnRequest>"
    )
    # Raw DEFLATE: zlib output without its 2-byte header and checksum.
    raw = zlib.compress(xml.encode())[2:-4]
    return base64.b64encode(raw).decode()


def parse_assertion(saml_response_b64):
    """Pull out of a SAMLResponse what validate.sh checks."""
    root = ET.fromstring(base64.b64decode(saml_response_b64))
    status = root.find("samlp:Status/samlp:StatusCode", NS)
    assertion = root.find("saml:Assertion", NS)
    out = {
        "status": status.get("Value", "").rsplit(":", 1)[-1]
        if status is not None else "",
        "response_signed": root.find("ds:Signature", NS) is not None,
    }
    if assertion is None:
        return {**out, "signed": False, "member_of": []}
    name_id = assertion.find("saml:Subject/saml:NameID", NS)
    confirm = assertion.find(
        "saml:Subject/saml:SubjectConfirmation/saml:SubjectConfirmationData",
        NS)
    conditions = assertion.find("saml:Conditions", NS)
    audience = assertion.find(
        "saml:Conditions/saml:AudienceRestriction/saml:Audience", NS)
    attrs = {}
    for attr in assertion.iter(f"{{{NS['saml']}}}Attribute"):
        attrs[attr.get("Name")] = [
            v.text for v in attr.findall("saml:AttributeValue", NS)]
    return {
        **out,
        "signed": assertion.find("ds:Signature", NS) is not None,
        "name_id": name_id.text if name_id is not None else "",
        "audience": audience.text if audience is not None else "",
        "member_of": attrs.get("memberOf", []),
        "destination": root.get("Destination", ""),
        "recipient": confirm.get("Recipient", "") if confirm is not None
        else "",
        "lifetime": [conditions.get("NotBefore", ""),
                     conditions.get("NotOnOrAfter", "")]
        if conditions is not None else [],
        "attributes": sorted(attrs),
    }


def mode_saml(browser, upn, tenant):
    """Run mode "saml" and print the JSON object."""
    password = os.environ["SIGNIN_PASSWORD"]
    totp_file = os.environ["SIGNIN_TOTP_FILE"]
    context = browser.new_context(locale="en-US")
    page = context.new_page()
    page.set_default_timeout(30000)
    caught = {}

    def note(request):
        if request.url.startswith(ACS) and request.method == "POST" \
                and "body" not in caught:
            caught["body"] = request.post_data or ""

    page.on("request", note)

    def done(_pg):
        return {"result": "assertion"} if caught else None

    query = urllib.parse.urlencode({"SAMLRequest": authn_request()})
    page.goto(f"https://login.microsoftonline.com/{tenant}/saml2?{query}",
              wait_until="domcontentloaded")
    out = drive(page, upn, password, totp_file, done)
    if out.get("result") != "assertion":
        # Entra shows AADSTS errors (for example an unknown reply URL) on
        # its own page: report the code.
        found = re.search(r"AADSTS\d+[^<\n]{0,160}", page.content())
        if found:
            out["detail"] = found.group(0)
        print(json.dumps(out))
        return
    form = urllib.parse.parse_qs(caught["body"])
    parsed = parse_assertion(form["SAMLResponse"][0])
    print(json.dumps({**out, **parsed}))


# ==============================================================================
# MODE "warp": ENROLLING A WARP DEVICE
# ==============================================================================

def mode_warp(browser, upn, team_domain):
    """Run mode "warp" and print the registration link as JSON."""
    password = os.environ["SIGNIN_PASSWORD"]
    totp_file = os.environ["SIGNIN_TOTP_FILE"]
    context = browser.new_context(locale="en-US")
    page = context.new_page()
    page.set_default_timeout(30000)
    caught = {}

    # The success page sends the browser to com.cloudflare.warp://...,
    # which no app here handles; note it as it starts. The same link is
    # also on the page as "Open Cloudflare WARP".
    def note(request):
        if request.url.startswith("com.cloudflare.warp://"):
            caught.setdefault("url", request.url)

    page.on("request", note)

    def done(pg):
        if caught:
            return {"result": "token"}
        host = urlparse(pg.url).hostname or ""
        if host == team_domain:
            found = re.search(r'com\.cloudflare\.warp://[^"\'<\s]+',
                              pg.content())
            if found:
                caught["url"] = found.group(0).replace("&amp;", "&")
                return {"result": "token"}
            if "does not have access" in pg.content():
                return {"result": "denied"}
        return None

    page.goto(f"https://{team_domain}/warp", wait_until="domcontentloaded")
    out = drive(page, upn, password, totp_file, done)
    if out.get("result") == "token":
        out["url"] = caught["url"]
    else:
        out["final_url"] = page.url
    print(json.dumps(out))


def main():
    """Dispatch to a mode."""
    if len(sys.argv) != 4 or sys.argv[1] not in ("saml", "warp"):
        sys.exit(__doc__)
    with sync_playwright() as pw:
        browser = pw.chromium.launch()
        try:
            if sys.argv[1] == "saml":
                mode_saml(browser, sys.argv[2], sys.argv[3])
            else:
                mode_warp(browser, sys.argv[2], sys.argv[3])
        except (PlaywrightError, RuntimeError, OSError, ET.ParseError) as err:
            print(json.dumps({"result": "error",
                              "detail": str(err).splitlines()[0][:160]}))
        browser.close()


if __name__ == "__main__":
    main()
