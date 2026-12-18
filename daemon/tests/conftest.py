import tempfile

import pytest


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture(autouse=True)
def isolated_broker(monkeypatch):
    # AF_UNIX paths must fit macOS's 104-byte sun_path, even under pytest.
    with tempfile.TemporaryDirectory(dir="/tmp") as root:
        monkeypatch.setenv("OPENDIVE_MCP_SOCKET", f"{root}/broker.sock")
        yield


@pytest.fixture(autouse=True)
def isolated_recorder(tmp_path, monkeypatch):
    monkeypatch.setattr("opendive_daemon.harness.Router.preconnect", noop_warmup)
    root = tmp_path / "logs"
    monkeypatch.setenv("OPENDIVE_LOG_DIR", str(root))
    return root


async def noop_warmup(self):
    pass
