"""Smoke tests for the Cloud in a Bottle packaging: the stack boots, the owner is signed in automatically, and
nobody else gets in."""

import subprocess

import httpx
import requests
from openhost_test_harness import OpenhostStack


def test_health_check(stack: OpenhostStack) -> None:
    response = httpx.get(f"{stack.app_url}/up", timeout=30)
    assert response.status_code == 200


def test_anonymous_visitor_is_refused_by_router(stack: OpenhostStack) -> None:
    response = httpx.get(f"{stack.url}/", timeout=30, follow_redirects=False)
    # A fully private app is a 404 to anyone the router hasn't authenticated.
    assert response.status_code == 404


def test_forged_owner_header_is_dropped_by_router(stack: OpenhostStack) -> None:
    # The router drops client-sent X-OpenHost-* headers, so forging it gets the same 404.
    response = httpx.get(f"{stack.url}/", headers={"X-OpenHost-Is-Owner": "true"}, timeout=30)
    assert response.status_code == 404


def test_owner_is_signed_in_and_sent_to_onboarding(stack: OpenhostStack) -> None:
    session: requests.Session = stack.owner_session
    response = session.get(f"{stack.url}/", timeout=60)
    assert response.status_code == 200, response.text[:2000]
    # A brand-new owner lands in Sure's onboarding rather than on the sign-in or sign-up form.
    assert "/onboarding" in response.url, response.url
    assert "/sessions/new" not in response.url
    assert "/registration" not in response.url


def test_sign_in_page_redirects_signed_in_owner_home(stack: OpenhostStack) -> None:
    session = stack.owner_session
    session.get(f"{stack.url}/", timeout=60)
    # Drop Sure's own session cookie so only the router's owner credential is left.
    for cookie in list(session.cookies):
        if cookie.name == "sure_session_token":
            session.cookies.clear(cookie.domain, cookie.path, cookie.name)
    assert "session_token" in {cookie.name for cookie in session.cookies}
    response = session.get(f"{stack.url}/sessions/new", timeout=60)
    assert response.status_code == 200, response.text[:2000]
    assert "/sessions/new" not in response.url, response.url


def test_sure_cookie_does_not_shadow_router_cookie(stack: OpenhostStack) -> None:
    # Both the router and Sure call their login cookie `session_token`. The packaging renames Sure's on the wire;
    # without that, the second request carries two `session_token` cookies and the router refuses it.
    session = stack.owner_session
    for _ in range(3):
        response = session.get(f"{stack.url}/", timeout=60)
        assert response.status_code == 200, response.text[:2000]
    names = {cookie.name for cookie in session.cookies if "sure" in cookie.domain or cookie.domain.startswith("sure.")}
    assert "sure_session_token" in names, names
    assert "session_token" not in names, names


def test_owner_user_is_a_single_super_admin(stack: OpenhostStack) -> None:
    stack.owner_session.get(f"{stack.url}/", timeout=60)
    stack.owner_session.get(f"{stack.url}/", timeout=60)
    query = "SELECT count(*), string_agg(role, ',') FROM users"
    out = subprocess.run(
        [
            "podman", "exec", stack.container_name,
            "setpriv", "--reuid=postgres", "--regid=postgres", "--init-groups",
            "psql", "-h", "/run/sure-postgres", "-d", "sure_production", "-tAc", query,
        ],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    assert out == "1|super_admin", out
