from collections.abc import Iterator

import pytest
from openhost_test_harness import OpenhostStack


@pytest.fixture(scope="session")
def stack() -> Iterator[OpenhostStack]:
    """Build bottle/Dockerfile, run it per cloudinabottle.toml, and front it with the real router.

    The Rails build (bundle install + assets:precompile) and first boot (initdb + db:prepare) are slow, hence the
    long deploy timeout.
    """
    with OpenhostStack(deploy_timeout=1800) as s:
        yield s
