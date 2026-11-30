"""Build a bounded, verified streaming derivative; never edit the archived source."""
from dataclasses import dataclass
from fractions import Fraction
import json
import math
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory


PROFILE_VERSION = 1
EQ = "bass=g=2.5:f=150:w=0.75,treble=g=1.75:f=3200:w=0.8"
TARGET = "loudnorm=I=-11:TP=-2:LRA=11"


@dataclass(frozen=True)
class Enhancement:
    path: Path | None
    audio_mastered: bool
    picture_upscaled: bool
    original_lufs: float | None
    output_lufs: float | None
    output_peak: float | None


def picture_dimensions(video):
    """Only reconstruct SDR 8-bit square-pixel video in its original orientation."""
    width, height = video.get("width", 0), video.get("height", 0)
    if (min(width, height) <= 0 or min(width, height) >= 1080 or max(width, height) >= 2160
            or video.get("pix_fmt") != "yuv420p" or video.get("sample_aspect_ratio") not in (None, "1:1", "0:1")
            or video.get("color_transfer") in ("smpte2084", "arib-std-b67", "reserved")
            or video.get("color_space") in ("reserved", "bt2020nc", "bt2020c")
            or video.get("color_primaries") == "bt2020"
            or video.get("field_order") not in (None, "unknown", "progressive")
            or any(side.get("rotation", 0) or "rotation" not in side for side in video.get("side_data_list", []))):
        return None
    gain = min(2, 1080 / min(width, height), 2160 / max(width, height))
    if gain < 1.08:  # Avoid a new encode for barely larger output.
        return None
    return (2 * round(width * gain / 2), 2 * round(height * gain / 2))


def _run(args):
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
    call = subprocess.run(args, capture_output=True, encoding="utf-8", errors="replace", timeout=600, creationflags=flags)
    if call.returncode:
        raise ValueError("FFmpeg could not read or enhance this archived clip")
    return call


def _probe(path, ffprobe):
    value = json.loads(_run([ffprobe, "-v", "error", "-show_streams", "-show_format", "-of", "json", str(path)]).stdout)
    video = next((s for s in value["streams"] if s["codec_type"] == "video" and not s.get("disposition", {}).get("attached_pic")), None)
    audio = next((s for s in value["streams"] if s["codec_type"] == "audio"), None)
    duration = float(value["format"]["duration"])
    if not video or not math.isfinite(duration) or duration <= 0:
        raise ValueError("Archived clip is missing a playable picture or duration")
    return video, audio, duration


def _measure(path, ffmpeg, filters):
    run = _run([ffmpeg, "-hide_banner", "-nostdin", "-nostats", "-threads", "2", "-filter_threads", "1", "-i", str(path),
                "-map", "0:a:0", "-vn", "-af", filters + TARGET + ":print_format=json", "-f", "null", "-"])
    report, _ = json.JSONDecoder().raw_decode(run.stderr[run.stderr.rfind("{"):])
    fields = ("input_i", "input_tp", "input_lra", "input_thresh", "target_offset")
    result = [float(report[field]) for field in fields]
    return result if all(math.isfinite(n) for n in result) and result[0] > -60 else None


def _measure_audio(path, audio, ffmpeg):
    pre_filter = ""
    try:
        stats = _measure(path, ffmpeg, EQ + ",")
    except ValueError:
        if audio.get("channels") != 2:
            raise
        # A single corrupt AAC frame can report an unsupported mid-stream channel
        # layout (e.g. LFE+LFE2). Pin stereo before the filter graph and retry.
        pre_filter = "channelmap=0|1:stereo,"
        stats = _measure(path, ffmpeg, pre_filter + EQ + ",")
    if not stats:
        return None, pre_filter, None
    original_lufs = stats[0]
    if stats[0] > -0.5:
        # FFmpeg loudnorm rejects measured_I > 0 LUFS; pre-attenuate hot tracks.
        pre_filter += "volume=-6dB,"
        stats = _measure(path, ffmpeg, pre_filter + EQ + ",")
    return stats, pre_filter, original_lufs


def _decoded_audio_duration(path, audio, ffmpeg, pre_filter=""):
    rate = int(audio["sample_rate"])
    channels = int(audio["channels"])
    args = [ffmpeg, "-hide_banner", "-nostdin", "-loglevel", "error", "-threads", "2",
            "-i", str(path), "-map", f"0:{audio['index']}", "-vn"]
    if pre_filter:
        args += ["-af", pre_filter.rstrip(",")]
    args += ["-ar", str(rate), "-ac", str(channels), "-f", "f32le", "-"]
    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(subprocess, "BELOW_NORMAL_PRIORITY_CLASS", 0)
    proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, creationflags=flags)
    total_bytes = 0
    assert proc.stdout is not None and proc.stderr is not None
    try:
        while chunk := proc.stdout.read(65536):
            total_bytes += len(chunk)
        proc.wait(timeout=600)
    finally:
        proc.stdout.close()
        proc.stderr.close()
    if proc.returncode:
        raise ValueError("FFmpeg could not read or enhance this archived clip")
    return total_bytes / (4 * channels * rate)


def _audio_timing(path, video, audio, ffmpeg, pre_filter=""):
    if not audio or audio.get("codec_name") != "aac":
        return 1, None
    adur = _time(audio, "duration")
    vdur = _time(video, "duration")
    rate = int(audio["sample_rate"])
    is_he_aac = "HE-AAC" in str(audio.get("profile") or "")
    frame_samples = 2048 if is_he_aac else 1024
    nb_frames = int(audio.get("nb_frames") or 0)
    if nb_frames > 0 and adur is not None and abs(adur - nb_frames * frame_samples / rate) <= 0.015:
        return 1, None
    pcm_dur = _decoded_audio_duration(path, audio, ffmpeg, pre_filter=pre_filter)
    if (pcm_dur > 1.0 and adur is not None and vdur is not None
            and abs(vdur - adur) <= 0.45
            and 1.85 <= adur / pcm_dur <= 2.15
            and 1.85 <= vdur / pcm_dur <= 2.15):
        # Detect viral -itsscale 2 stretched-stts uploads whose audio packets
        # carry 2x sample durations (leaving 44-64ms gaps that silence AVPlayer).
        return 2, pcm_dur
    return 1, pcm_dur


def _verify_audio(path, ffmpeg):
    run = _run([ffmpeg, "-hide_banner", "-nostdin", "-nostats", "-threads", "2", "-filter_threads", "1", "-i", str(path),
                "-map", "0:a:0", "-vn", "-af", "ebur128=peak=true:framelog=verbose", "-f", "null", "-"])
    summary = run.stderr.rsplit("Summary:", 1)[-1]
    integrated = re.search(r"\bI:\s+([\d.-]+) LUFS", summary)
    peak = re.search(r"\bPeak:\s+([\d.-]+) dBFS", summary)
    return (float(integrated[1]), float(peak[1])) if integrated and peak else None


def _audio_filter(stats, correction=0, *, pre_filter="", limit_peaks=False):
    integrated, peak, lra, threshold, offset = stats
    if limit_peaks:
        # 192 kHz oversampled brickwall limiter for clips where FFmpeg's 2-pass
        # linear loudnorm emits transient peak overshoots above -1 dBFS.
        normalize = (f"volume={-11 - integrated + correction:+.4f}dB,"
                     "aresample=192000,alimiter=limit=0.70:attack=5:release=50:level=disabled")
    elif integrated < -2 and peak + (-11 - integrated) <= -2:
        # A fixed gain preserves dynamics and does not ramp in at the start.
        normalize = f"volume={-11 - integrated + correction:+.4f}dB"
    else:
        measured_lra = max(0, min(99, lra))
        normalize = (f"{TARGET}:linear=true:measured_I={integrated}:measured_TP={peak}:measured_LRA={measured_lra}"
                     f":measured_thresh={threshold}:offset={max(-10, min(10, offset))}")
        if correction:
            normalize += f",volume={correction:+.4f}dB"
    return pre_filter + EQ + "," + normalize


def _encode(src, dst, video, audio, dimensions, stats, ffmpeg, correction=0, *,
            pre_filter="", limit_peaks=False, itsscale=1, pcm_duration=None, copy_timestamps=True):
    args = [ffmpeg, "-hide_banner", "-nostdin", "-loglevel", "error", "-y", "-threads", "2", "-filter_threads", "2"]
    if itsscale > 1:
        # Undo -itsscale 2 on video via input timestamp scaling (bit-exact video
        # copy, restoring true 60/120 fps) while decoding unstretched 1x audio.
        args += ["-itsscale", f"{1 / itsscale:.6f}", "-i", str(src), "-i", str(src),
                 "-map", f"0:{video['index']}"]
        if audio:
            args += ["-map", f"1:{audio['index']}"]
    else:
        if copy_timestamps:
            args += ["-copyts", "-start_at_zero"]
        args += ["-i", str(src), "-map", f"0:{video['index']}"]
        if audio:
            args += ["-map", f"0:{audio['index']}"]
    if dimensions:
        width, height = dimensions
        # Preserve phone hardware decode, source cadence and the source DAR.
        bitrate = min(3500, max(650, int(video.get("bit_rate") or 0) * 3 // 1000))
        args += ["-vf", f"scale={width}:{height}:flags=lanczos,unsharp=3:3:0.28:3:3:0",
                 "-fps_mode", "passthrough", "-c:v", "libx264", "-preset", "veryfast", "-crf", "17",
                 "-maxrate", f"{bitrate}k", "-bufsize", f"{bitrate * 2}k", "-threads:v", "2", "-pix_fmt", "yuv420p"]
    else:
        args += ["-c:v", "copy"]
        if video.get("codec_name") == "hevc":
            args += ["-tag:v", "hvc1"]
    if stats:
        # Keep the source sample rate/channels. AAC-LC at a high bitrate keeps
        # the extra audio traffic small even for a very low original bitrate.
        channels = audio["channels"]
        rate = int(audio["sample_rate"])
        filters = _audio_filter(stats, correction, pre_filter=pre_filter, limit_peaks=limit_peaks) + f",aresample={rate}"
        # Dynamic loudnorm can emit a padded terminal analysis block. Keep the
        # true audio length (within a sample), rather than adding a loop gap.
        audio_duration = _time(audio, "duration")
        target_duration = (pcm_duration if pcm_duration and (itsscale > 1 or not audio_duration or pcm_duration < audio_duration)
                           else audio_duration)
        if target_duration is not None and target_duration > 0:
            filters += f",atrim=end_sample={round(target_duration * rate)}"
        start_time = _time(audio, "start_time") or 0
        if itsscale > 1 or abs(start_time) <= 0.005:
            # Exact sample-grid timebase ensures uniform 1024-sample AAC-LC stts.
            filters += f",asettb=1/{rate},asetpts=N"
        else:
            filters += ",asetpts=N/SR/TB+STARTPTS"
        args += ["-af", filters, "-ar", str(rate), "-c:a", "aac",
                 "-b:a", f"{min(384, 112 * channels)}k"]
    else:
        args += ["-c:a", "copy"]
    _run(args + ["-movflags", "+faststart", str(dst)])


def _time(track, key):
    try:
        return float(track[key])
    except (ValueError, KeyError, TypeError):
        return None


def _relative_rate(source, result, scale=1):
    try:
        return abs(float((Fraction(source) * scale) / Fraction(result)) - 1)
    except (ValueError, ZeroDivisionError, TypeError):
        return 0  # Some source files do not report a rate.


def _validate(source, processed, dimensions, *, itsscale=1, pcm_duration=None):
    video, audio, duration = source
    picture, sound, length = processed
    if bool(sound) != bool(audio):
        raise ValueError("Enhancement changed the track set or media duration")
    if itsscale > 1:
        vdur = (_time(video, "duration") or duration) / itsscale
        expected_duration = max(vdur, pcm_duration or vdur)
        if abs(expected_duration - length) > 0.15:
            raise ValueError("Enhancement changed the track set or media duration")
    else:
        max_dur_delta = 0.065
        if pcm_duration is not None:
            max_dur_delta = min(0.25, max(0.065, abs(duration - pcm_duration) + 0.045))
        if abs(duration - length) > max_dur_delta:
            raise ValueError("Enhancement changed the track set or media duration")
    expected = dimensions or (video["width"], video["height"])
    if (picture["width"], picture["height"]) != expected or (dimensions and picture.get("codec_name") != "h264"):
        raise ValueError("Enhancement did not produce the expected picture")
    if video.get("nb_frames") and picture.get("nb_frames") and video["nb_frames"] != picture["nb_frames"]:
        raise ValueError("Enhancement changed the number of video frames")
    rate_tolerance = 0.01 if itsscale > 1 else 0.005
    if _relative_rate(video.get("avg_frame_rate"), picture.get("avg_frame_rate"), scale=itsscale) > rate_tolerance:
        raise ValueError("Enhancement changed the video cadence")
    if sound:
        if (audio["channels"], audio["sample_rate"]) != (sound["channels"], sound["sample_rate"]):
            raise ValueError("Enhancement changed the audio channel count or sample rate")
        is_he_aac = "HE-AAC" in str(audio.get("profile") or "")
        frame_samples = 2048 if is_he_aac else 1024
        trim = max(0.055 if is_he_aac else 0.026, frame_samples / int(audio["sample_rate"]) + 0.005)
        a_start, b_start = _time(audio, "start_time"), _time(sound, "start_time")
        if itsscale > 1:
            if b_start is not None and abs(b_start) > trim:
                raise ValueError("Enhancement shifted or truncated the audio")
        elif a_start is not None and b_start is not None and abs(a_start - b_start) > trim:
            raise ValueError("Enhancement shifted or truncated the audio")
        expected_audio_dur = pcm_duration if pcm_duration is not None else _time(audio, "duration")
        b_dur = _time(sound, "duration")
        if expected_audio_dur is not None and b_dur is not None and abs(expected_audio_dur - b_dur) > trim:
            raise ValueError("Enhancement shifted or truncated the audio")


def enhance(source, output, *, ffmpeg="ffmpeg", ffprobe="ffprobe", allow_upscale=True):
    source, output = Path(source), Path(output)
    if source.resolve() == output.resolve():
        raise ValueError("Never write enhanced playback over the archive")
    original = _probe(source, ffprobe)
    video, audio, _ = original
    dimensions = picture_dimensions(video) if allow_upscale else None
    stats, pre_filter, original_lufs = _measure_audio(source, audio, ffmpeg) if audio else (None, "", None)
    itsscale, pcm_duration = _audio_timing(source, video, audio, ffmpeg, pre_filter=pre_filter) if stats else (1, None)
    if not dimensions and not stats:
        return Enhancement(None, False, False, None, None, None)
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=output.parent, prefix="stream-quality-") as tmp:
        temp = Path(tmp) / "enhanced.mp4"
        copy_timestamps = True

        def run_pass(correction=0, *, limit_peaks=False):
            nonlocal dimensions, pcm_duration, copy_timestamps
            for _ in range(3):
                try:
                    _encode(source, temp, video, audio, dimensions, stats, ffmpeg, correction=correction,
                            pre_filter=pre_filter, limit_peaks=limit_peaks, itsscale=itsscale,
                            pcm_duration=pcm_duration, copy_timestamps=copy_timestamps)
                    _validate(original, _probe(temp, ffprobe), dimensions, itsscale=itsscale, pcm_duration=pcm_duration)
                    break
                except ValueError as exc:
                    msg = str(exc)
                    if dimensions and msg == "Enhancement changed the video cadence":
                        dimensions = None
                        continue
                    if copy_timestamps and itsscale == 1 and msg == "Enhancement changed the track set or media duration":
                        copy_timestamps = False
                        continue
                    if stats and pcm_duration is None and msg == "Enhancement shifted or truncated the audio":
                        pcm_duration = _decoded_audio_duration(source, audio, ffmpeg, pre_filter=pre_filter)
                        continue
                    raise
            return _verify_audio(temp, ffmpeg) if stats else None

        def audio_ok(measured):
            if not stats:
                return True
            if not measured or measured[1] > -1:
                return False
            if original_lufs < -16 and measured[0] < original_lufs + 1:
                return False
            if original_lufs < -14 and measured[0] < -15 and measured[0] < original_lufs + 1:
                return False
            return True

        measured = run_pass()
        if stats and measured and measured[1] > -1:
            measured = run_pass(correction=-1.8 - measured[1])
        if stats and not audio_ok(measured):
            measured = run_pass(limit_peaks=True)
        if stats and measured and measured[1] > -1:
            measured = run_pass(correction=-1.8 - measured[1], limit_peaks=True)
        if stats and not audio_ok(measured):
            raise ValueError("Enhanced audio failed the loudness or peak check")
        temp.replace(output)
    return Enhancement(output, bool(stats), bool(dimensions), original_lufs,
                       measured[0] if measured else None, measured[1] if measured else None)
