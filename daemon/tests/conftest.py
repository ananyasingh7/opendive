import pytest


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture(autouse=True)
def isolated_recorder(tmp_path, monkeypatch):
    monkeypatch.setattr("opendive_daemon.harness.Router.preconnect", noop_warmup)
    root = tmp_path / "logs"
    monkeypatch.setenv("OPENDIVE_LOG_DIR", str(root))
    return root


async def noop_warmup(self):
    pass
