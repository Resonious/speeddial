#!/usr/bin/env python3
"""Reject Android release mappings that break JNI calls (shared_preferences + WebRTC)."""

import pathlib
import sys

JNI_TYPES = (
    "kotlin.Unit",
    "kotlin.Result",
    "kotlin.Result$Failure",
    "kotlin.coroutines.Continuation",
    "kotlin.coroutines.intrinsics.CoroutineSingletons",
    "kotlin.coroutines.intrinsics.IntrinsicsKt",
)

# Phone builds link io.github.webrtc-sdk:android, whose native library calls
# org.jni_zero.JniZero from JNI_OnLoad. Wear builds do not include WebRTC.
WEBRTC_JNI_TYPES = (
    "org.webrtc.PeerConnectionFactory",
    "org.jni_zero.JniZero",
)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: check_android_jni.py <release/mapping.txt>")
    path = pathlib.Path(sys.argv[1])
    lines = path.read_text().splitlines()
    mappings = set(lines)
    required = list(JNI_TYPES)
    if any(line.startswith("org.webrtc.") for line in lines):
        required.extend(WEBRTC_JNI_TYPES)
    missing = [name for name in required if f"{name} -> {name}:" not in mappings]
    if missing:
        raise SystemExit(
            f"{path}: JNI types were renamed or removed: {', '.join(missing)}"
        )
    print(f"{path}: Kotlin/WebRTC JNI names preserved")


if __name__ == "__main__":
    main()
