#!/usr/bin/env python3
"""Human-in-the-loop adapter for orchestrator.js, exposed as a browser UI.

Plays either role (a human, via microphone/speakers in the browser)
against whatever system (or another human) is plugged into the other
role through orchestrator.js. Bridges fastrtc's browser-facing WebRTC
leg to a second WebRTC leg (aiortc) that speaks orchestrator.js's
signaling contract, the same one used by adapters/moshi_adapter.js,
adapters/freezeOmni_adapter.js and adapters/gptRealtime_adapter.js.

Usage:
    python webui/human_adapter.py --role A --signal-url ws://localhost:9100/signal
    python webui/human_adapter.py --role B --signal-url ws://localhost:9100/signal --ui-port 7861

Run two instances (one per role, on different --ui-port values) against
the same orchestrator to have two humans talk to each other.
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import os

import numpy as np
from fastrtc import AsyncStreamHandler, Stream, get_turn_credentials, wait_for_item

from orchestrator_client import OrchestratorClient

logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("human_adapter")


class OrchestratorBridgeHandler(AsyncStreamHandler):
    """Bridges the browser's mic/speaker audio to an OrchestratorClient."""

    def __init__(self, signal_url: str, wire_sample_rate: int, role: str = "A"):
        super().__init__(
            input_sample_rate=wire_sample_rate,
            output_sample_rate=wire_sample_rate,
        )
        self.signal_url = signal_url
        self.wire_sample_rate = wire_sample_rate
        self.role = role
        self.client: OrchestratorClient | None = None

    def copy(self) -> "OrchestratorBridgeHandler":
        return OrchestratorBridgeHandler(self.signal_url, self.wire_sample_rate, self.role)

    async def start_up(self) -> None:
        self.client = OrchestratorClient(self.signal_url, self.wire_sample_rate, self.role)
        await self.client.connect()
        logger.info("Connected to orchestrator at %s as Role %s", self.signal_url, self.role)

    async def receive(self, frame: tuple[int, np.ndarray]) -> None:
        if self.client is None:
            return
        _, samples = frame
        await self.client.send_audio(samples.reshape(-1))

    async def emit(self):
        if self.client is None:
            return None
        samples = await wait_for_item(self.client.inbound_queue)
        if samples is None:
            return None
        return (self.wire_sample_rate, samples.reshape(1, -1))

    async def shutdown(self) -> None:
        if self.client is not None:
            await self.client.close()
            self.client = None


def build_stream(signal_url: str, wire_sample_rate: int, role: str = "A") -> Stream:
    handler = OrchestratorBridgeHandler(signal_url, wire_sample_rate, role)
    # Without a TURN relay, browsers behind a different NAT/VPN than this
    # server (e.g. colleagues connecting over the public gradio.live share
    # link) can fail ICE negotiation entirely ("connection failed" on
    # record) since no direct or STUN-reflexive candidate pair succeeds.
    return Stream(
        handler=handler,
        modality="audio",
        mode="send-receive",
        rtc_configuration=get_turn_credentials,
    )


def parse_args() -> argparse.Namespace:
    default_signal_port = os.environ.get("SIGNAL_PORT", "9100")
    default_signal_url = f"ws://localhost:{default_signal_port}/signal"
    default_wire_rate = int(os.environ.get("WIRE_SAMPLE_RATE", "48000"))

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--role",
        choices=["A", "B"],
        default="A",
        help="Which orchestrator role this browser UI plays (default: A)",
    )
    parser.add_argument(
        "--signal-url",
        default=default_signal_url,
        help=f"orchestrator.js signaling WebSocket URL (default: {default_signal_url})",
    )
    parser.add_argument(
        "--wire-sample-rate",
        type=int,
        default=default_wire_rate,
        help=f"PCM16 sample rate used on the orchestrator wire (default: {default_wire_rate})",
    )
    parser.add_argument(
        "--ui-port",
        type=int,
        default=int(os.environ.get("HUMAN_UI_PORT", "7860")),
        help="Port for the browser UI (default: 7860)",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    stream = build_stream(args.signal_url, args.wire_sample_rate, args.role)
    logger.info(
        "Launching human adapter UI on port %d (Role %s -> %s)",
        args.ui_port, args.role, args.signal_url,
    )
    stream.ui.launch(server_name='0.0.0.0', server_port=args.ui_port, share=True)


if __name__ == "__main__":
    main()
