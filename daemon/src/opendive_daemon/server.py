"""Process-owned broker, with a session-scoped fallback for embedded ASGI hosts."""

import logging
from contextvars import ContextVar

from .mcp_broker import MCPBroker

_process_broker = ContextVar("opendive_broker", default=None)


class BrokerServer(MCPBroker):
    async def listen(self):
        try:
            await self.start()
        except OSError as exc:
            logging.getLogger(__name__).warning(
                "mcp.unavailable reason=%s", type(exc).__name__
            )

    async def negotiate(self, session):
        if "mcp_broker" in session.capabilities:
            self.session = session
            await self.listen()
        else:
            await self.detach(session)

    async def detach(self, session):
        if self.session is session:
            self.session = None
            if self is not _process_broker.get():
                await self.close()


def broker_for_connection():
    return _process_broker.get() or BrokerServer(None)


async def serve(port, launch, run):
    broker = BrokerServer(None)
    token = _process_broker.set(broker)
    try:
        await broker.listen()
        await run(port, launch)
    finally:
        _process_broker.reset(token)
        await broker.close()


def main():
    """The module and installed console script share one launch parser."""
    from .main import main as launch

    launch()
