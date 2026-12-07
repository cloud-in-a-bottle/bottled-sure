from collections.abc import Iterator
from pathlib import Path

import pytest
from openhost_test_harness import OpenhostStack

MOCK_LLM_DIR = Path(__file__).parent / "mock_llm_provider"


def _deploy_mock_llm(stack: OpenhostStack) -> None:
    # Before Sure deploys, as when the owner already runs the Bifrost app: Sure should pick it up at boot.
    stack.deploy_app(f"file://{MOCK_LLM_DIR}")


@pytest.fixture(scope="session")
def stack() -> Iterator[OpenhostStack]:
    """Build bottle/Dockerfile, run it per cloudinabottle.toml next to a mock LLM service, behind the real router.

    The Rails build (bundle install + assets:precompile) and first boot (initdb + db:prepare) are slow, hence the
    long deploy timeout. Sure's manifest grants (the llm service's full_access) are granted at install.
    """
    with OpenhostStack(deploy_timeout=1800, pre_deploy=_deploy_mock_llm) as s:
        yield s
