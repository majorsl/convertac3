# Information

These scripts will determine if a file has audio tracks that aren't ac3 or eac3 and attempt to re-encode the audio track(s) to eac3.

*NOTE: due to the current limitations of ffmpeg, eac3 conversion is limited to 5.1 audio and formats with more channels will be downmixed.*

Lossy sources are not inflated: the E-AC-3 bitrate is capped at 1.5x the source bitrate (lossless sources use a fixed table).

Track titles are normalized and undefined languages are fixed.

The original file will be removed after the new file is successfully processed only if a re-encode took place, otherwise the metadata will be added or updated in place.

# convertac3

This script will convert a single file. Call the script with a trailing file path and it will process the items in that location. This is useful to call with a tool like Tdarr for use in a flow. Your Tdarr OS will still require the below dependencies.  If Tdarr ever includes the below items available to flows, I'd probably do a proper plug-in for it.

*Requirements*

1. ffmpeg
2. mkvpropedit
3. ffprobe

*AI Disclosure*

Much of the script is written by me, however, some of the more complex items such as language formatting, detection, and parsing I needed some help with how to accomplish. AI was used to help write some of these functions with me doing code review and testing. AI did not have direct access to modify this script, I used browser chat with needed copy/pasted sections for assistance. AI also assisted with the version change summaries.
