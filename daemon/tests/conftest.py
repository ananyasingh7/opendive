import pytest


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture(autouse=True)
def isolated_recorder(tmp_path, monkeypatch):
    root = tmp_path / "logs"
    monkeypatch.setenv("OPENDIVE_LOG_DIR", str(root))
    return root
