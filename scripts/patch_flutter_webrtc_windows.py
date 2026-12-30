from pathlib import Path
import os
import re

PACKAGE_VERSION = "1.8.0"
RELATIVE_SOURCE = Path("common/cpp/src/flutter_peerconnection.cc")
BASE_SOURCE = Path("common/cpp/src/flutter_webrtc_base.cc")
PATCH_MARKER = "instantMirrorWindowsAudioPlayout"
BASE_PATCH_MARKER = "instantMirrorWindowsAudioPlayoutInit"

BASE_INIT_OLD = """  audio_device_ = factory_->GetAudioDevice();
  video_device_ = factory_->GetVideoDevice();
"""

BASE_INIT_NEW = """  audio_device_ = factory_->GetAudioDevice();
  // instantMirrorWindowsAudioPlayoutInit: subscribe-only receivers never call
  // getUserMedia, so select the default speaker as soon as the ADM exists.
  if (audio_device_.get()) {
    const int16_t playout_devices = audio_device_->PlayoutDevices();
    if (playout_devices > 0) {
      audio_device_->SetPlayoutDevice(0);
      audio_device_->SetSpeakerVolume(255);
    }
  }
  video_device_ = factory_->GetVideoDevice();
"""

PLAYOUT_SNIPPET = """    // instantMirrorWindowsAudioPlayout: the Windows receiver never calls
    // getUserMedia, and flutter_webrtc 1.8.0 only selects a playout device
    // during local audio capture. Without this, remote phone audio is decoded
    // and then dropped because ADM playout never starts.
    if (0 == track->kind().std_string().compare("audio") &&
        base_ != nullptr && base_->audio_device_.get()) {
      const int16_t playout_devices = base_->audio_device_->PlayoutDevices();
      if (playout_devices > 0) {
        base_->audio_device_->SetPlayoutDevice(0);
        base_->audio_device_->SetSpeakerVolume(255);
      }
    }
"""

BROKEN_HELPER = """
void EnsureInstantMirrorWindowsAudioPlayout(
    FlutterWebRTCBase* base,
    scoped_refptr<RTCMediaTrack> track) {
  // instantMirrorWindowsAudioPlayout: the Windows receiver never calls
  // getUserMedia, and flutter_webrtc 1.8.0 only selects a playout device
  // during local audio capture. Without this, remote phone audio is decoded
  // and then dropped because ADM playout never starts.
  if (!track.get() || 0 != track->kind().std_string().compare("audio")) {
    return;
  }
  if (base == nullptr || !base->audio_device_.get()) {
    return;
  }
  const int16_t playout_devices = base->audio_device_->PlayoutDevices();
  if (playout_devices > 0) {
    base->audio_device_->SetPlayoutDevice(0);
  }
}

"""

ON_ADD_TRACK_OLD = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
  }

  std::vector<scoped_refptr<RTCMediaStream>> mediaStreams;
"""

ON_ADD_TRACK_BROKEN = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
    EnsureInstantMirrorWindowsAudioPlayout(base_, track);
  }

  std::vector<scoped_refptr<RTCMediaStream>> mediaStreams;
"""

ON_ADD_TRACK_NEW = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
""" + PLAYOUT_SNIPPET + """  }

  std::vector<scoped_refptr<RTCMediaStream>> mediaStreams;
"""

ON_TRACK_OLD = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
  }
  EncodableMap params;
  EncodableList streams_info;
"""

ON_TRACK_BROKEN = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
    EnsureInstantMirrorWindowsAudioPlayout(base_, track);
  }
  EncodableMap params;
  EncodableList streams_info;
"""

ON_TRACK_NEW = """  if (track.get()) {
    remote_tracks_[track->id().std_string()] = track;
""" + PLAYOUT_SNIPPET + """  }
  EncodableMap params;
  EncodableList streams_info;
"""


def cache_roots():
    roots = []
    if os.environ.get("PUB_CACHE"):
        roots.append(Path(os.environ["PUB_CACHE"]))
    roots.extend([
        Path.home() / ".pub-cache",
        Path.home() / "AppData/Local/Pub/Cache",
        Path(os.environ.get("LOCALAPPDATA", "")) / "Pub/Cache"
        if os.environ.get("LOCALAPPDATA") else Path("/nonexistent"),
    ])
    return roots


def locate_package():
    for root in cache_roots():
        hosted = root / "hosted" / "pub.dev"
        if not hosted.exists():
            continue
        for package in hosted.glob("flutter_webrtc-*"):
            manifest = package / "pubspec.yaml"
            if not manifest.exists():
                continue
            version = re.search(
                r"^version:\s*([^\s]+)", manifest.read_text(encoding="utf-8"), re.M
            )
            if version and version.group(1) == PACKAGE_VERSION:
                return package
    raise SystemExit(
        f"Could not find flutter_webrtc {PACKAGE_VERSION} in the Pub cache. "
        "Run flutter pub get before this script."
    )


def restore_broken_helper_patch(text):
    if "EnsureInstantMirrorWindowsAudioPlayout" not in text:
        return text
    text = text.replace(BROKEN_HELPER, "", 1)
    text = text.replace(ON_ADD_TRACK_BROKEN, ON_ADD_TRACK_OLD, 1)
    text = text.replace(ON_TRACK_BROKEN, ON_TRACK_OLD, 1)
    return text


def apply_windows_audio_device_init_patch(package):
    source = package / BASE_SOURCE
    if not source.exists():
        raise SystemExit(f"Missing flutter_webrtc Windows base source: {source}")
    text = source.read_text(encoding="utf-8")
    if BASE_PATCH_MARKER in text:
        print("flutter_webrtc Windows audio device init patch already applied")
        return
    if BASE_INIT_OLD not in text:
        raise SystemExit("Could not locate flutter_webrtc audio device init for playout")
    text = text.replace(BASE_INIT_OLD, BASE_INIT_NEW, 1)
    if BASE_PATCH_MARKER not in text:
        raise SystemExit("Windows audio device init patch was incomplete")
    source.write_text(text, encoding="utf-8")
    print(f"Applied Windows playback audio device init patch in {package}")


def apply_windows_audio_playout_patch(package):
    source = package / RELATIVE_SOURCE
    if not source.exists():
        raise SystemExit(f"Missing flutter_webrtc Windows source: {source}")
    text = source.read_text(encoding="utf-8")
    text = restore_broken_helper_patch(text)
    if (
        PATCH_MARKER in text
        and "base_->audio_device_->SetPlayoutDevice(0);" in text
        and "EnsureInstantMirrorWindowsAudioPlayout" not in text
    ):
        if "base_->audio_device_->SetSpeakerVolume(255);" not in text:
            text = text.replace(
                "        base_->audio_device_->SetPlayoutDevice(0);\n",
                "        base_->audio_device_->SetPlayoutDevice(0);\n"
                "        base_->audio_device_->SetSpeakerVolume(255);\n",
            )
        source.write_text(text, encoding="utf-8")
        print("flutter_webrtc Windows audio playout patch already applied")
        apply_windows_audio_device_init_patch(package)
        return

    if ON_ADD_TRACK_OLD not in text:
        raise SystemExit("Could not locate flutter_webrtc OnAddTrack body for audio playout")
    if ON_TRACK_OLD not in text:
        raise SystemExit("Could not locate flutter_webrtc OnTrack body for audio playout")

    text = text.replace(ON_ADD_TRACK_OLD, ON_ADD_TRACK_NEW, 1)
    text = text.replace(ON_TRACK_OLD, ON_TRACK_NEW, 1)
    if (
        PATCH_MARKER not in text
        or "base_->audio_device_->SetPlayoutDevice(0);" not in text
        or "EnsureInstantMirrorWindowsAudioPlayout" in text
    ):
        raise SystemExit("Windows audio playout patch was incomplete")
    source.write_text(text, encoding="utf-8")
    print(f"Applied Windows playback audio playout patch in {package}")
    apply_windows_audio_device_init_patch(package)


def main():
    apply_windows_audio_playout_patch(locate_package())


if __name__ == "__main__":
    main()
