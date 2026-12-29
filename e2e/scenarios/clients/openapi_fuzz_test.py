"""OpenAPI contract fuzzing against the real daemon HTTP API.

Fuzzes the live daemon's HTTP handlers against ``docs/openapi.yaml`` using
Schemathesis (built on Hypothesis and ``hypothesis_profiles``) to catch
request/response schema drift, undocumented status codes, wrong content types,
missing response headers, and unexpected 5xx errors that lower tiers cannot see
because routing, middleware, content negotiation, and extension dispatch only
meet in the assembled daemon.
"""

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import dataclass
from typing import Any

import requests
import schemathesis
import yaml
from hypothesis import HealthCheck, given, settings
from schemathesis.config import SchemathesisConfig
from schemathesis.core.failures import FailureGroup
from schemathesis.core.result import Ok

import hypothesis_profiles
from harness import ROOT, Albedo

OPENAPI_PATH = ROOT / "docs/openapi.yaml"

# Endpoints enforce semantic, filesystem, precondition (ETag / If-Match), and
# resource-existence rules beyond JSON Schema, so schema-valid generated inputs
# legitimately return 4xx responses. Keep every other Schemathesis contract
# check enabled (status_code_conformance, content_type_conformance,
# response_schema_conformance, response_headers_conformance,
# not_a_server_error, etc.).
EXCLUDED_CHECKS = [schemathesis.checks.positive_data_acceptance]

# Operations excluded from live fuzzing because they would terminate the test
# daemon mid-run, spawn external network / SSH / provider side effects, or
# launch companion / gateway processes.
EXCLUDED_OPERATIONS: dict[tuple[str, str], str] = {
    ("POST", "/server/shutdown"): "drains and stops the test daemon mid-run",
    ("POST", "/hosts/{host}/probe"): "runs SSH probes to arbitrary generated hosts",
    ("POST", "/sessions/{session_id}/move"): (
        "initiates SSH session transfers to external hosts"
    ),
    ("PUT", "/auth/logins/{login_id}"): (
        "starts provider OAuth/device-code flows with outbound HTTP or local listeners"
    ),
    ("PATCH", "/server/iroh"): (
        "reconfigures iroh pairing and can start the companion against external relays"
    ),
    ("DELETE", "/server/iroh"): "stops/disables the iroh pairing companion",
    ("POST", "/server/iroh/invitations"): (
        "enables iroh pairing and launches the companion against external relays"
    ),
    ("POST", "/server/iroh/moves"): (
        "starts a relay move via the iroh companion against external relays"
    ),
    ("POST", "/server/iroh/moves/{move}"): (
        "confirms a relay move through an external iroh relay"
    ),
    ("POST", "/server/mesh/membership/invitations"): (
        "turns on linking and starts its controller against external relays"
    ),
    ("POST", "/server/mesh/membership/join"): (
        "turns on linking and contacts the ticket's computer through external relays"
    ),
    ("POST", "/extensions/discord/bots"): (
        "starts live Discord gateway bot connections"
    ),
    ("PATCH", "/extensions/discord/bots/{bot_id}"): (
        "updates/restarts live Discord gateway bot connections"
    ),
}

CONTRACT_CONFIG = SchemathesisConfig.from_dict(
    {
        # Stop a streamed response, such as the proxy's chat completions,
        # right after its first event.
        "max-stream-events": 1,
        "request-timeout": 5,
    }
)


@dataclass(frozen=True)
class _SeededRequest:
    method: str
    path: str
    expected_status: int = 200
    needs_session: bool = False
    query_session: bool = False
    query_workspace: bool = False
    query_profile: bool = False


SEEDED_READ_REQUESTS: tuple[_SeededRequest, ...] = (
    _SeededRequest("GET", "/server"),
    _SeededRequest("GET", "/models", query_profile=True),
    _SeededRequest("GET", "/auth"),
    _SeededRequest("GET", "/storage"),
    _SeededRequest("GET", "/usage"),
    _SeededRequest("GET", "/workspaces"),
    _SeededRequest("GET", "/hosts"),
    _SeededRequest("GET", "/settings"),
    _SeededRequest("GET", "/settings/capabilities"),
    _SeededRequest("GET", "/settings/extension_settings"),
    _SeededRequest("GET", "/settings/extensions"),
    _SeededRequest("GET", "/settings/mcp"),
    _SeededRequest("GET", "/settings/models"),
    _SeededRequest("GET", "/settings/providers"),
    _SeededRequest("GET", "/settings/ui"),
    _SeededRequest("GET", "/transfers/protocol"),
    _SeededRequest("GET", "/sessions"),
    _SeededRequest("GET", "/sessions/{session_id}", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/configuration", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/context", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/history", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/status", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/catalog", needs_session=True),
    _SeededRequest(
        "GET",
        "/sessions/{session_id}/changes",
        expected_status=409,
        needs_session=True,
    ),
    _SeededRequest("GET", "/sessions/{session_id}/media", needs_session=True),
    _SeededRequest("GET", "/sessions/{session_id}/requests", needs_session=True),
    _SeededRequest("GET", "/extensions/webhooks/hooks"),
    _SeededRequest(
        "GET", "/extensions/webhooks/permissions/{session_id}", needs_session=True
    ),
    _SeededRequest("GET", "/extensions/discord/bots"),
    _SeededRequest("GET", "/extensions/photon/status"),
    _SeededRequest("GET", "/extensions/proxy/v1/models"),
    _SeededRequest("GET", "/extensions/work/items", query_workspace=True),
    _SeededRequest("GET", "/extensions/paperclips/items"),
    _SeededRequest("GET", "/extensions/personas/items", query_workspace=True),
    _SeededRequest("GET", "/extensions/schedule/jobs", query_session=True),
    _SeededRequest("GET", "/extensions/artifacts/items"),
    _SeededRequest("GET", "/extensions/skills/loads", query_session=True),
    _SeededRequest("GET", "/extensions/web-search/providers"),
    _SeededRequest("GET", "/extensions/ask/attention"),
    _SeededRequest("GET", "/extensions/ask/embeddings"),
    _SeededRequest("GET", "/extensions/browser/sessions"),
    _SeededRequest(
        "GET", "/extensions/browser/sessions/{session_id}", needs_session=True
    ),
    _SeededRequest(
        "GET", "/extensions/run/sessions/{session_id}/jobs", needs_session=True
    ),
    _SeededRequest(
        "GET",
        "/extensions/run/sessions/{session_id}/jobs/recent",
        needs_session=True,
    ),
    _SeededRequest(
        "GET", "/extensions/mail/sessions/{session_id}/queue", needs_session=True
    ),
    _SeededRequest(
        "GET", "/extensions/questions/sessions/{session_id}", needs_session=True
    ),
)


def _load_schema() -> Any:
    raw = yaml.safe_load(OPENAPI_PATH.read_text())
    return schemathesis.openapi.from_dict(raw, config=CONTRACT_CONFIG)


def _prepare_extensions(app: Albedo) -> None:
    """Mount optional extensions so their live HTTP services are fuzzed too."""
    app.write_extensions(
        {
            "enabled": {
                "proxy": True,
                "discord": True,
                "photon": True,
                "webhooks": True,
            }
        }
    )


def _clamp_long_poll(case: Any) -> None:
    """Cap ``POST /mail/forwarded/collect`` long-poll waits so fuzz cases finish
    immediately instead of holding the socket open for up to five minutes."""
    if (
        case.operation.method.upper() == "POST"
        and case.operation.path == "/mail/forwarded/collect"
        and isinstance(case.body, dict)
    ):
        # JSON Schema integers include 60000.0. Only shorten actual waits,
        # leaving invalid delays in the cases that exercise rejection.
        wait = case.body.get("wait_ms")
        if isinstance(wait, bool) or not isinstance(wait, (int, float)):
            return
        if wait > 0 and (isinstance(wait, int) or wait.is_integer()):
            case.body = {**case.body, "wait_ms": 0}


@contextmanager
def checked(checks: list[str], label: str) -> Generator[None]:
    """Record a failing check under `label` and go on to the next."""
    try:
        yield
    except (Exception, FailureGroup) as failure:  # noqa: BLE001
        checks.append(f"{label}: {failure!r}")


def _check_seeded_reads(
    schema: Any,
    app: Albedo,
    http_session: requests.Session,
    auth_headers: dict[str, str],
    session_id: str,
    checks: list[str],
) -> None:
    for seeded in SEEDED_READ_REQUESTS:
        operation = schema[seeded.path][seeded.method]
        path_params = {"session_id": session_id} if seeded.needs_session else {}
        query: dict[str, Any] = {}
        if seeded.query_session:
            query["session_id"] = session_id
        if seeded.query_workspace:
            query["workspace"] = str(app.workspace)
        if seeded.query_profile and app.profile is not None:
            query["provider_profile"] = app.profile
        case = operation.Case(
            path_parameters=path_params,
            query=query or None,
        )
        with checked(checks, f"{seeded.method} {seeded.path}"):
            response = case.call_and_validate(
                base_url=app.base,
                session=http_session,
                headers=auth_headers,
                excluded_checks=EXCLUDED_CHECKS,
            )
            assert response.status_code == seeded.expected_status, (
                f"{seeded.method} {seeded.path}: {response.content[:200]!r}"
            )


def _check_named_regressions(
    schema: Any,
    app: Albedo,
    http_session: requests.Session,
    auth_headers: dict[str, str],
    checks: list[str],
) -> None:
    # A concrete path wins even if a template would accept the method.
    # Exercise the full Allow set through the daemon and an installed service.
    for method, template in (
        ("GET", "/transfers/check"),
        ("GET", "/auth/keys/{account_id}"),
        ("POST", "/auth/logins/{login_id}"),
        ("GET", "/auth/accounts/{account_id}"),
        ("PUT", "/extensions/proxy/v1/files"),
    ):
        path = template.format(account_id="sample", login_id="sample")
        with checked(checks, f"{method} {path}"):
            response = http_session.request(
                method, app.base + path, headers=auth_headers, timeout=5
            )
            assert response.status_code == 405
            allowed = {m.strip() for m in response.headers["Allow"].split(",")}
            assert allowed == {m.upper() for m in schema[template]}

    regressions: list[tuple[str, str, str, dict[str, Any], int]] = [
        (
            "terminal_non_websocket_problem400",
            "/terminals/{terminal_id}",
            "GET",
            {"path_parameters": {"terminal_id": "fuzz-term"}},
            400,
        ),
        (
            "paperclips_nul_message_400",
            "/extensions/paperclips/items",
            "POST",
            {"body": {"message": "\u0000"}},
            400,
        ),
        (
            "paperclips_huge_id_400",
            "/extensions/paperclips/items/{item_id}",
            "DELETE",
            {"path_parameters": {"item_id": "999999999999999999999999999999"}},
            400,
        ),
        (
            "schedule_huge_id_400",
            "/extensions/schedule/jobs/{job_id}",
            "PATCH",
            {
                "path_parameters": {"job_id": "999999999999999999999999999999"},
                "body": {"prompt": "ping"},
            },
            400,
        ),
        (
            "work_huge_id_400",
            "/extensions/work/items/{item_id}",
            "GET",
            {
                "path_parameters": {"item_id": "999999999999999999999999999999"},
                "query": {"workspace": str(app.workspace)},
            },
            400,
        ),
        (
            "models_unknown_provider_profile_409",
            "/models",
            "GET",
            {"query": {"provider_profile": "unknown-profile"}},
            409,
        ),
    ]
    for label, path, method, case_kwargs, expected_status in regressions:
        with checked(checks, label):
            case = schema[path][method].Case(**case_kwargs)
            response = case.call_and_validate(
                base_url=app.base,
                session=http_session,
                headers=auth_headers,
                excluded_checks=EXCLUDED_CHECKS,
            )
            assert response.status_code == expected_status


def test_daemon_operations_conform_to_openapi() -> None:
    schema = _load_schema()
    with (
        Albedo(prepare=_prepare_extensions) as app,
        requests.Session() as http_session,
    ):
        # Each check below runs on after another fails; all are reported.
        checks: list[str] = []
        auth_headers = {"Authorization": f"Bearer {app.connection['token']}"}
        session_id = app.session(name="contract-fuzz")

        # 1. Validate 200 JSON responses on real seeded resources.
        _check_seeded_reads(schema, app, http_session, auth_headers, session_id, checks)

        # 2. Named regressions for bugs discovered by contract fuzzing.
        _check_named_regressions(schema, app, http_session, auth_headers, checks)

        # 3. Verify unauthenticated requests return schema-valid 401 on
        # DaemonBearer routes.
        for path in ("/server", "/sessions", "/settings", "/models"):
            with checked(checks, f"GET {path}"):
                case = schema[path]["GET"].Case()
                response = case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    excluded_checks=EXCLUDED_CHECKS,
                )
                assert response.status_code == 401

        # 4. Fuzz all non-excluded operations against the live daemon.
        failures: list[str] = []
        total_operations = 0
        fuzzed = 0
        for result in schema.get_all_operations():
            assert isinstance(result, Ok)
            total_operations += 1
            operation = result.ok()
            key = (operation.method.upper(), operation.path)
            if key in EXCLUDED_OPERATIONS:
                continue
            fuzzed += 1

            @settings(
                max_examples=hypothesis_profiles.cases(12),
                deadline=None,
                suppress_health_check=[
                    HealthCheck.too_slow,
                    HealthCheck.filter_too_much,
                    HealthCheck.data_too_large,
                ],
            )
            @given(case=operation.as_strategy())
            def run_operation(case: Any) -> None:
                _clamp_long_poll(case)
                case.call_and_validate(
                    base_url=app.base,
                    session=http_session,
                    headers=auth_headers,
                    excluded_checks=EXCLUDED_CHECKS,
                )

            with checked(failures, f"{key[0]} {key[1]}"):
                run_operation()

        assert checks == []
        assert fuzzed > 0
        assert fuzzed == total_operations - len(EXCLUDED_OPERATIONS)
        assert not failures, f"{len(failures)}/{fuzzed} operations failed:\n\n" + (
            "\n" + "=" * 72 + "\n"
        ).join(failures[:25])
