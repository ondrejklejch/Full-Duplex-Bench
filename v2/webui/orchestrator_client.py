"""Python WebRTC client for orchestrator.js, played as Role A or Role B.

Mirrors the signaling contract used by the existing Node adapters
(adapters/moshi_adapter.js, adapters/freezeOmni_adapter.js,
adapters/gptRealtime_adapter.js):

  -> {"role": "A"|"B", "type": "offer", "sdp": ...}
  -> {"role": "A"|"B", "type": "candidate", "candidate": {...}}
  <- {"type": "ready"}
  <- {"role": "A"|"B", "type": "answer", "sdp": ...}
  <- {"role": "A"|"B", "type": "candidate", "candidate": {...}}

Audio on the wire is PCM16 mono at WIRE_SAMPLE_RATE, paced in exact
10ms frames (see orchestrator.js's forwardBuffers/pacer).
"""

from __future__ import annotations

import asyncio
import fractions
import json
import logging
import time

import numpy as np
import websockets
from aiortc import MediaStreamTrack, RTCPeerConnection, RTCSessionDescription
from aiortc.sdp import candidate_from_sdp
from av import AudioFrame
from av.frame import Frame

logger = logging.getLogger("orchestrator_client")

FRAME_MS = 10


class PacedQueueAudioTrack(MediaStreamTrack):
    """Outbound track: emits 10ms PCM16 mono frames from an internal buffer.

    Underruns are padded with silence rather than blocking, matching the
    orchestrator's own pacer semantics so the human's silence/pauses are
    forwarded faithfully instead of stalling the wire cadence.
    """

    kind = "audio"

    # Cap on how much unplayed mic audio we'll hold before dropping the
    # oldest excess. Without this, if write() (mic input) ever runs even
    # slightly faster than the fixed 10ms real-time drain in recv(), _buf
    # grows without bound and latency creeps up over the course of a call
    # instead of leveling off.
    MAX_BUFFER_MS = 200

    def __init__(self, sample_rate: int):
        super().__init__()
        self._sample_rate = sample_rate
        self._samples_per_frame = sample_rate * FRAME_MS // 1000
        self._max_buffer_bytes = int(sample_rate * (self.MAX_BUFFER_MS / 1000)) * 2
        self._buf = bytearray()
        self._lock = asyncio.Lock()
        self._timestamp = 0
        self._start_time: float | None = None

    async def write(self, pcm16_bytes: bytes) -> None:
        async with self._lock:
            self._buf.extend(pcm16_bytes)
            if len(self._buf) > self._max_buffer_bytes:
                del self._buf[: len(self._buf) - self._max_buffer_bytes]

    async def _read_frame_bytes(self) -> bytes:
        frame_bytes = self._samples_per_frame * 2
        async with self._lock:
            if len(self._buf) >= frame_bytes:
                out = bytes(self._buf[:frame_bytes])
                del self._buf[:frame_bytes]
                return out
            if len(self._buf) > 0:
                out = bytes(self._buf) + b"\x00" * (frame_bytes - len(self._buf))
                self._buf.clear()
                return out
            return b"\x00" * frame_bytes

    async def recv(self) -> Frame:
        if self._start_time is None:
            self._start_time = time.monotonic()
        else:
            target = self._start_time + self._timestamp / self._sample_rate
            delay = target - time.monotonic()
            if delay > 0:
                await asyncio.sleep(delay)

        raw = await self._read_frame_bytes()
        frame = AudioFrame(format="s16", layout="mono", samples=self._samples_per_frame)
        frame.planes[0].update(raw)
        frame.sample_rate = self._sample_rate
        frame.pts = self._timestamp
        frame.time_base = fractions.Fraction(1, self._sample_rate)
        self._timestamp += self._samples_per_frame
        return frame


class OrchestratorClient:
    """Connects to orchestrator.js as the given role and bridges PCM16 audio."""

    def __init__(self, signal_url: str, wire_sample_rate: int, role: str = "A"):
        if role not in ("A", "B"):
            raise ValueError(f"role must be 'A' or 'B', got {role!r}")
        self.signal_url = signal_url
        self.wire_sample_rate = wire_sample_rate
        self.role = role
        self.outbound_track = PacedQueueAudioTrack(wire_sample_rate)
        # Frames here are ~20ms each (aiortc's default Opus frame size), so a
        # maxsize of 200 would allow ~4s of latency to build up before the
        # drop-oldest logic below even kicks in. Cap much tighter so drift
        # can't silently accumulate into multi-second delay.
        self.inbound_queue: asyncio.Queue[np.ndarray] = asyncio.Queue(maxsize=15)
        self._pc = RTCPeerConnection()
        self._ws: websockets.WebSocketClientProtocol | None = None
        self._recv_task: asyncio.Task | None = None
        self._ws_task: asyncio.Task | None = None

    async def connect(self) -> None:
        self._pc.addTrack(self.outbound_track)

        @self._pc.on("track")
        def on_track(track):
            if track.kind != "audio":
                return
            logger.info("Received inbound audio track from orchestrator")
            self._recv_task = asyncio.ensure_future(self._consume_inbound(track))

        self._ws = await websockets.connect(self.signal_url)
        self._ws_task = asyncio.ensure_future(self._ws_loop())

        # aiortc gathers ICE candidates up front and embeds them in the SDP
        # before setLocalDescription() resolves (no trickle emission on our
        # side), so we only need to send the single offer below.
        offer = await self._pc.createOffer()
        await self._pc.setLocalDescription(offer)
        await self._ws.send(json.dumps({
            "role": self.role,
            "type": "offer",
            "sdp": self._pc.localDescription.sdp,
        }))
        logger.info("Sent offer to orchestrator at %s as Role %s", self.signal_url, self.role)

    async def _ws_loop(self) -> None:
        assert self._ws is not None
        async for raw in self._ws:
            data = json.loads(raw)
            if data.get("type") == "ready":
                continue
            if data.get("role") != self.role:
                continue
            if data["type"] == "answer":
                await self._pc.setRemoteDescription(
                    RTCSessionDescription(sdp=data["sdp"], type="answer")
                )
                logger.info("Applied orchestrator answer")
            elif data["type"] == "candidate":
                c = data.get("candidate") or {}
                if not c.get("candidate"):
                    continue
                try:
                    await self._pc.addIceCandidate(_parse_candidate(c))
                except Exception:
                    logger.exception("Failed to add remote ICE candidate")

    async def _consume_inbound(self, track) -> None:
        while True:
            try:
                frame: AudioFrame = await track.recv()
            except Exception:
                logger.info("Inbound orchestrator track ended")
                return
            # aiortc's OpusDecoder always decodes to stereo (hardcoded), even
            # though the orchestrator sends mono; to_ndarray() returns packed
            # interleaved samples as a single (1, N) row, so a plain
            # reshape(-1) would treat L/R pairs as twice as many mono samples
            # (2x speed/pitch on playback). Downmix to mono properly instead.
            raw = frame.to_ndarray().reshape(-1)
            channels = len(frame.layout.channels)
            if channels > 1:
                raw = raw.reshape(-1, channels).mean(axis=1)
            samples = raw.astype(np.int16)
            try:
                self.inbound_queue.put_nowait(samples)
            except asyncio.QueueFull:
                # Drop oldest to keep latency bounded rather than blocking playback.
                try:
                    self.inbound_queue.get_nowait()
                except asyncio.QueueEmpty:
                    pass
                self.inbound_queue.put_nowait(samples)

    async def send_audio(self, samples: np.ndarray) -> None:
        """Queue PCM16 mono samples (at wire_sample_rate) to send to orchestrator."""
        await self.outbound_track.write(samples.astype("<i2").tobytes())

    async def close(self) -> None:
        for task in (self._recv_task, self._ws_task):
            if task is not None:
                task.cancel()
        if self._ws is not None:
            await self._ws.close()
        await self._pc.close()


def _parse_candidate(candidate: dict):
    """Parse a browser/wrtc-style candidate dict into an aiortc RTCIceCandidate."""
    sdp = candidate["candidate"]
    if sdp.startswith("candidate:"):
        sdp = sdp.split(":", 1)[1]
    ice = candidate_from_sdp(sdp)
    ice.sdpMid = candidate.get("sdpMid")
    ice.sdpMLineIndex = candidate.get("sdpMLineIndex")
    return ice
