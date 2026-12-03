#!/usr/bin/env bash
# Version 3.4.1-single
#
# Audio normalization/conversion for a single MKV file.
#
# Usage: ./eac3convertsingle.sh [-n|--dry-run] [--] /path/to/file.mkv
#
# - Audio tracks that are not AC-3/E-AC-3 are converted to E-AC-3
#   (Dolby Digital Plus). Anything with more than 6 channels is
#   downmixed to 5.1 as part of the conversion.
# - Existing AC-3/E-AC-3 tracks are never re-encoded and never remuxed
#   on their own; only their metadata is updated in place via
#   mkvpropedit.
# - Track titles are normalized.
# - Undefined-language (und) tracks are NOT retagged. The tag stays "und"
#   and the title uses UND_LABEL (default "English (und)"), unless the
#   title names another language (see 3.1.0 below).
# - Lossy sources are not inflated: the E-AC-3 bitrate is capped at
#   1.5x the source bitrate (lossless sources use a fixed table).
#
# Environment overrides:
#   FFMPEG_BIN, FFPROBE_BIN, MKVPROPEDIT_BIN, UND_LABEL, COMPAT_MODE
#
# Exit codes:
#   0  success (converted, metadata-only, or nothing to do)
#   1  ffmpeg / ffprobe / mkvpropedit / verification failure
#   2  usage or missing-file error
#   3  missing dependency
#
# 3.4.1-single:
#   - Compatibility-track matching compares languages by name, so tags that
#     mean the same language match: en / eng / en-US, fr / fre / fra,
#     de / ger / deu, zh / zho / chi, and so on. Before, the raw tags were
#     compared, so a TrueHD tagged "eng" and an AC-3 tagged "en" were not
#     seen as a pair and the TrueHD was converted into a duplicate track.
#
# 3.4.0-single:
#   - All track naming now comes from the shared track naming block, which
#     is identical in every script (see track-naming.sh), so this script,
#     mkv_metadata_normalize_single.sh and convertsub.sh produce the same
#     title for the same track and never rename each other's work.
#     check-naming.sh verifies the blocks match.
#   - Title text, language names, channel names and codec names no longer
#     have separate copies here. Atmos is detected from the shared codec
#     label (any ffprobe profile containing "Atmos").
#
# 3.3.2-single:
#   - A track whose Matroska commentary flag is set but whose title does not
#     say commentary is now titled like other commentary:
#       ""                  -> "English Commentary Dolby Digital Plus 5.1"
#       "Harold Remis"      -> "English Commentary - Harold Remis Dolby Digital Plus 5.1"
#     Titles that already say commentary are handled as before.
#
# 3.3.1-single:
#   - Compatibility matching now compares the track "kind": main, commentary
#     or audio description. A 5.1 AC-3 commentary (or audio description)
#     track is never treated as the compatibility track for the main
#     TrueHD/DTS, so the main track is no longer dropped because of it.
#     A track counts as commentary if its Matroska commentary flag is set OR
#     its title says so, and as audio description if the visually-impaired
#     flag is set or the title says "description"/"descriptive".
#
# 3.3.0-single:
#   - Compatibility tracks. A file often has a lossless/object-audio track
#     (e.g. TrueHD Atmos) plus an AC-3 or E-AC-3 "compatibility" track in the
#     same language. Converting the TrueHD would just create a second AC-3
#     type track. Now, if an AC-3/E-AC-3 track with the same language, at
#     least as many channels as the converted output would have (max 6), and
#     the same kind (main / commentary / audio description) already exists,
#     the track is
#     handled according to COMPAT_MODE:
#       drop    - remove it (default)
#       keep    - leave it exactly as it is, not converted, not removed
#       convert - old behavior: convert it anyway
#   - When a removed track was the default audio track and its compatibility
#     track was not, the compatibility track becomes the default.
#   - Output audio indexes are tracked separately from input indexes, so
#     remux options and mkvpropedit selectors stay correct after a removal.
#   - Output verification expects the removed streams to be gone.
#
# 3.2.0-single:
#   - Commentary titles keep their role and name text, matching the other
#     scripts. Previously only "Commentary by/with/featuring ..." kept its
#     name; "Director Commentary - Harold Remis" collapsed to
#     "English Commentary ...". Unnamed commentary now keeps its role
#     ("English Director & Cast Commentary ...").
#   - Old codec/channel suffixes from other tools (DTS, DTS-HD MA, TrueHD,
#     AAC, FLAC ...) are stripped before rebuilding, so they no longer end
#     up inside a preserved commentary name.
#   - Added has_word(), is_commentary(), commentary_role_label() and
#     commentary_names(), copied from the metadata script.
#
# 3.1.0-single:
#   - Language handling for undefined (und) tracks now matches the other
#     scripts (convertsub, metadata normalizer, audio cleanup):
#       * The language tag is left as "und" instead of being set to eng.
#       * The title uses UND_LABEL ("English (und)") so you can tell the
#         track was never tagged English.
#       * If the title names another language ("Japanese 5.1",
#         "Hong Kong Traditional"), the track is treated as that language:
#         an existing AC-3/E-AC-3 track is left completely alone, and a
#         track that has to be converted gets a title using that language
#         name. The tag is still not changed.
#   - build_title() also accepts a plain "English " prefix when the
#     display name is "English (und)".
#   - LANG_OVERRIDE is no longer used.
#
# Note: the naming block is shared. Edit track-naming.sh, copy the block into
# every script, and run check-naming.sh. Other scripts that name tracks must
# use the same block or they will fight this one.

set -uo pipefail

FFMPEG_BIN="${FFMPEG_BIN:-$(command -v ffmpeg || true)}"
FFPROBE_BIN="${FFPROBE_BIN:-$(command -v ffprobe || true)}"
MKVPROPEDIT_BIN="${MKVPROPEDIT_BIN:-$(command -v mkvpropedit || true)}"

# UND_LABEL (name for undefined-language tracks, default "English (und)")
# and AUDIO_PROFILE_DETAIL (default 1) live in the shared naming block below.

# What to do with a non-AC-3 track (e.g. TrueHD Atmos) when the file already
# has an AC-3/E-AC-3 track in the same language with at least as many
# channels (a "compatibility" track):
#   drop    - remove the non-AC-3 track instead of converting it (default)
#   keep    - leave it exactly as it is (not converted, not removed)
#   convert - convert it anyway (results in two AC-3 type tracks)
COMPAT_MODE="${COMPAT_MODE:-drop}"
case "$COMPAT_MODE" in
  drop|keep|convert) ;;
  *) echo "❌ COMPAT_MODE must be drop, keep or convert (got \"$COMPAT_MODE\")"; exit 2 ;;
esac

DRY_RUN=0
FILE=""
newfile=""

usage() {
  echo "Usage: $0 [-n|--dry-run] [--] <file.mkv>"
}

# --- Argument handling ---
while (( $# > 0 )); do
  case "$1" in
    -n|--dry-run) DRY_RUN=1 ;;
    -h|--help)    usage; exit 0 ;;
    --)           shift; FILE="${1:-}"; break ;;
    -*)           echo "❌ Unknown option: $1"; usage; exit 2 ;;
    *)            FILE="$1" ;;
  esac
  shift
done

if [[ -z "$FILE" ]]; then
  usage
  exit 2
fi

# Guard against filenames that look like options.
[[ "$FILE" == -* ]] && FILE="./$FILE"

if [[ ! -f "$FILE" ]]; then
  echo "❌ File not found: $FILE"
  exit 2
fi

# --- Verify required tools ---
if [[ ! -x "$FFPROBE_BIN" ]]; then
  echo "❌ ffprobe not found (set FFPROBE_BIN to override)"
  exit 3
fi

if [[ ! -x "$FFMPEG_BIN" ]]; then
  echo "❌ ffmpeg not found (set FFMPEG_BIN to override)"
  exit 3
fi

if [[ ! -x "$MKVPROPEDIT_BIN" ]]; then
  echo "❌ mkvpropedit not found (set MKVPROPEDIT_BIN to override)"
  exit 3
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "❌ jq not found in PATH"
  exit 3
fi

# --- Cleanup of temp file on any exit / interrupt ---
cleanup() {
  if [[ -n "$newfile" ]]; then
    rm -f -- "$newfile"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- Helper functions ---
# --- Shared track naming rules (identical in every script) ---

# >>> TRACK NAMING BLOCK v1 >>>
# Shared track-naming rules. This block is IDENTICAL in every script that
# names tracks (convertsub.sh, mkv_metadata_normalize_single.sh,
# eac3convertsingle.sh, audiocleanupsingle.sh), so the scripts never rename
# each other's work. track-naming.sh is the source of truth: after editing
# it, copy the block into the scripts and run check-naming.sh.
#
# <Lang> is the language name, or UND_LABEL for an undefined (und) language.
#
#   Audio     <Lang> <Codec> <Channels>
#             <Lang> [<Role> ]Commentary <Codec> <Channels>
#             <Lang> <named commentary title as written> <Codec> <Channels>
#   Subtitle  <Lang>
#             <Lang> [<Role> ]Commentary[ - <Names>]
#             either of the above followed by " SDH" and/or " (Forced)"
#
# Callers pass the flags they read from the file (commentary, hearing
# impaired, forced). A track whose language is undefined but whose title
# names another language is "foreign" (TL_FOREIGN=1): callers leave its
# language tag and title alone.

UND_LABEL="${UND_LABEL:-English (und)}"

# 1 = distinguish DTS / DTS-HD MA / DTS-HD HRA / DTS:X and TrueHD Atmos
# 0 = plain "DTS" / "Dolby TrueHD"
AUDIO_PROFILE_DETAIL="${AUDIO_PROFILE_DETAIL:-1}"

# Trim leading/trailing whitespace without xargs (which breaks on quotes).
trim_whitespace() {
    local value="$1"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    printf '%s' "$value"
}

# Lowercase, replace every non-alphanumeric character with a space, and
# pad with spaces so whole-word matching is a simple substring test.
# "Director's Commentary" -> " director s commentary "
norm_words() {
    local s="${1,,}"
    s="${s//[^[:alnum:]]/ }"
    printf ' %s ' "$s"
}

# has_word "<title>" "<word>"  -> success if <word> is a whole word.
has_word() {
    local n
    n="$(norm_words "$1")"
    [[ "$n" == *" $2 "* ]]
}

language_name() {
    local lang="$1"

    # Use the base language from BCP 47-style tags such as en-US
    # or khk-Cyrl.
    lang="${lang%%[-_]*}"

    case "${lang,,}" in
        en|eng)            echo "English" ;;
        ja|jpn)            echo "Japanese" ;;
        fr|fra|fre)        echo "French" ;;
        de|ger|deu)        echo "German" ;;
        es|spa)            echo "Spanish" ;;
        it|ita)            echo "Italian" ;;
        pt|por)            echo "Portuguese" ;;
        ru|rus)            echo "Russian" ;;
        zh|zho|chi|cn|cmn) echo "Chinese" ;;
        yue)               echo "Cantonese" ;;
        ko|kor)            echo "Korean" ;;
        ar|ara)            echo "Arabic" ;;
        nl|dut|nld)        echo "Dutch" ;;
        sv|swe)            echo "Swedish" ;;
        no|nor|nb|nob|nn|nno) echo "Norwegian" ;;
        da|dan)            echo "Danish" ;;
        fi|fin)            echo "Finnish" ;;
        pl|pol)            echo "Polish" ;;
        cs|ces|cze)        echo "Czech" ;;
        sk|slk|slo)        echo "Slovak" ;;
        sl|slv)            echo "Slovenian" ;;
        hr|hrv)            echo "Croatian" ;;
        sr|srp)            echo "Serbian" ;;
        bg|bul)            echo "Bulgarian" ;;
        ro|ron|rum)        echo "Romanian" ;;
        hu|hun)            echo "Hungarian" ;;
        uk|ukr)            echo "Ukrainian" ;;
        tr|tur)            echo "Turkish" ;;
        el|gre|ell)        echo "Greek" ;;
        he|heb)            echo "Hebrew" ;;
        hi|hin)            echo "Hindi" ;;
        ta|tam)            echo "Tamil" ;;
        te|tel)            echo "Telugu" ;;
        th|tha)            echo "Thai" ;;
        vi|vie)            echo "Vietnamese" ;;
        id|ind)            echo "Indonesian" ;;
        ms|msa|may)        echo "Malay" ;;
        fil|tl|tgl)        echo "Filipino" ;;
        fa|fas|per)        echo "Persian" ;;
        ca|cat)            echo "Catalan" ;;
        *)                 echo "$1" ;;
    esac
}

channel_name() {
    case "$1" in
        1)       echo "Mono" ;;
        2)       echo "Stereo" ;;
        3)       echo "3.0" ;;
        4)       echo "4.0" ;;
        5)       echo "5.0" ;;
        6)       echo "5.1" ;;
        7)       echo "6.1" ;;
        8)       echo "7.1" ;;
        0|"")    echo "" ;;
        *)       echo "${1}ch" ;;
    esac
}

codec_name() {
    case "$1" in
        eac3)      echo "Dolby Digital Plus" ;;
        ac3)       echo "Dolby Digital" ;;
        truehd)    echo "Dolby TrueHD" ;;
        dts)       echo "DTS" ;;
        aac)       echo "AAC" ;;
        opus)      echo "Opus" ;;
        flac)      echo "FLAC" ;;
        pcm*)      echo "PCM" ;;
        vorbis)    echo "Vorbis" ;;
        *)         echo "${1^^}" ;;
    esac
}

# Audio codec display name, using the ffprobe profile where it adds
# information (Atmos, DTS-HD variants).
audio_codec_display() {
    local codec="$1"
    local profile="${2:-}"

    # E-AC-3 Atmos (always on).
    case "$codec|$profile" in
        "eac3|"*"Atmos"*) echo "Dolby Digital Plus Atmos"; return ;;
    esac

    if [[ "$AUDIO_PROFILE_DETAIL" -eq 1 ]]; then
        case "$codec|$profile" in
            "truehd|"*"Atmos"*)   echo "Dolby TrueHD Atmos"; return ;;
            "dts|"*"DTS:X"*)      echo "DTS:X"; return ;;
            "dts|"*"DTS-HD MA"*)  echo "DTS-HD MA"; return ;;
            "dts|"*"DTS-HD HRA"*) echo "DTS-HD HRA"; return ;;
        esac
    fi

    codec_name "$codec"
}

# Guess a language from words in a track title, for tracks whose language
# tag is undefined. Prints a language name, or nothing if none is found.
# "English" wins if it appears anywhere. Whole words only.
#   "Hong Kong Traditional" -> Chinese
#   "Latin American"        -> Spanish
infer_lang_from_title() {
    local n pair
    n="$(norm_words "$1")"

    if [[ "$n" == *" english "* ]]; then
        echo "English"
        return 0
    fi

    local map=(
        "chinese:Chinese" "mandarin:Chinese" "cantonese:Chinese"
        "traditional:Chinese" "simplified:Chinese" "hong kong:Chinese"
        "taiwan:Chinese" "taiwanese:Chinese"
        "japanese:Japanese" "korean:Korean" "french:French"
        "german:German" "spanish:Spanish" "castilian:Spanish"
        "latin american:Spanish" "portuguese:Portuguese"
        "brazilian:Portuguese" "italian:Italian" "russian:Russian"
        "arabic:Arabic" "dutch:Dutch" "flemish:Dutch" "swedish:Swedish"
        "norwegian:Norwegian" "danish:Danish" "finnish:Finnish"
        "polish:Polish" "czech:Czech" "slovak:Slovak"
        "slovenian:Slovenian" "croatian:Croatian" "serbian:Serbian"
        "bulgarian:Bulgarian" "romanian:Romanian" "hungarian:Hungarian"
        "ukrainian:Ukrainian" "turkish:Turkish" "greek:Greek"
        "hebrew:Hebrew" "hindi:Hindi" "tamil:Tamil" "telugu:Telugu"
        "thai:Thai" "vietnamese:Vietnamese" "indonesian:Indonesian"
        "malay:Malay" "filipino:Filipino" "tagalog:Filipino"
        "persian:Persian" "farsi:Persian" "catalan:Catalan"
    )

    for pair in "${map[@]}"; do
        if [[ "$n" == *" ${pair%%:*} "* ]]; then
            echo "${pair#*:}"
            return 0
        fi
    done

    return 0
}

# resolve_track_language "<language tag>" "<title>"
#
# Sets (globals, so it can be called without a subshell):
#   TL_DISPLAY   language label used in the title
#   TL_FOREIGN   1 if the tag is undefined but the title names another
#                language (callers leave such a track alone)
#   TL_INFERRED  the language named by the title, if any
#
# A defined tag gives its language name. An undefined tag (und or empty)
# gives UND_LABEL, so you can see the track was never tagged English; the
# tag itself is never rewritten.
resolve_track_language() {
    local lang="${1,,}"
    local title="$2"
    local base="${lang%%[-_]*}"

    TL_FOREIGN=0
    TL_INFERRED=""

    if [[ -z "$base" || "$base" == "und" ]]; then
        TL_INFERRED="$(infer_lang_from_title "$title")"

        if [[ -n "$TL_INFERRED" && "$TL_INFERRED" != "English" ]]; then
            TL_FOREIGN=1
            TL_DISPLAY="$TL_INFERRED"
        else
            TL_DISPLAY="$UND_LABEL"
        fi
    else
        TL_DISPLAY="$(language_name "$lang")"
    fi
}

# Determine whether a subtitle is SDH/CC/HI (whole words only, so
# "Chinese", "Hindi", "Hitchcock" and "Phil" are not misdetected).
is_sdh() {
    local title="$1"
    local hearing="$2"
    local n

    [[ "$hearing" == "1" ]] && return 0

    n="$(norm_words "$title")"

    [[ "$n" == *" sdh "*     ||
       "$n" == *" cc "*      ||
       "$n" == *" hi "*      ||
       "$n" == *" hearing "* ||
       "$n" == *" deaf "*    ||
       "$n" == *" caption "* ||
       "$n" == *" captions "* ]]
}

# Is this title a commentary track?
# True if it contains commentary-related words as whole words.
# "Director's Cut" (a "cut" word with no "commentary" word) is not.
is_commentary() {
    local title="$1"
    local w
    local found=1

    for w in commentary commentaries commentator commentators comments \
             director directors cast producer producers writer writers \
             screenwriter screenwriters filmmaker filmmakers composer \
             composers cinematographer cinematographers editor editors; do
        if has_word "$title" "$w"; then
            found=0
            break
        fi
    done

    [[ "$found" -ne 0 ]] && return 1

    if has_word "$title" cut &&
       ! has_word "$title" commentary &&
       ! has_word "$title" commentaries; then
        return 1
    fi

    return 0
}

# Prints "[Role[ & Role]...] Commentary", e.g. "Director & Cast Commentary"
# or just "Commentary" when no role word is present.
commentary_role_label() {
    local title="$1"
    local roles=()
    local role_str=""

    if has_word "$title" director || has_word "$title" directors; then
        roles+=("Director")
    fi
    if has_word "$title" cast; then
        roles+=("Cast")
    fi
    if has_word "$title" producer || has_word "$title" producers; then
        roles+=("Producer")
    fi
    if has_word "$title" writer || has_word "$title" writers ||
       has_word "$title" screenwriter || has_word "$title" screenwriters; then
        roles+=("Writer")
    fi
    if has_word "$title" filmmaker || has_word "$title" filmmakers; then
        roles+=("Filmmaker")
    fi
    if has_word "$title" composer || has_word "$title" composers; then
        roles+=("Composer")
    fi
    if has_word "$title" cinematographer || has_word "$title" cinematographers; then
        roles+=("Cinematographer")
    fi
    if has_word "$title" editor || has_word "$title" editors; then
        roles+=("Editor")
    fi

    if [[ ${#roles[@]} -gt 0 ]]; then
        role_str=$(printf '%s & ' "${roles[@]}")
        role_str="${role_str% & } "
    fi

    printf '%sCommentary' "$role_str"
}

# Prints whatever is left of a commentary title after removing the track's
# own language label, role, SDH and boilerplate words, i.e. the person's
# name(s).
#   "Commentary by Director Harold Remis"            -> "Harold Remis"
#   "Commentary with Harold Ramis and Judd Apatow"   -> "Harold Ramis and Judd Apatow"
#   "English Director Commentary"                    -> ""
#
# commentary_names "<title>" [audio 0/1] ["<language label>"]
#   audio=1 additionally ignores codec and channel words, so a title this
#   family of scripts generated earlier ("English Commentary Dolby Digital
#   Stereo") is not mistaken for a named commentary.
#   The language label ("English (und)", "Japanese", ...) is the track's own;
#   only its words are removed, so a name like "Mark French" survives on an
#   English track.
commentary_names() {
    local title="$1"
    local audio="${2:-0}"
    local lang_disp="${3:-}"
    local t w lw core own
    local words=()
    local out=()
    # Kept in a variable: a literal "}" inside the bracket expression
    # would otherwise terminate the ${...//.../...} expansion early.
    local seps='[][(){}:,;]'

    # Words of the track's own language label, e.g. "English (und)" ->
    # english, und (plus "eng").
    own="$(norm_words "$lang_disp") und "
    [[ "$own" == *" english "* ]] && own+="eng "

    # Brackets and similar become spaces; hyphens inside names survive.
    t="${title//$seps/ }"
    read -ra words <<< "$t"

    for w in ${words[@]+"${words[@]}"}; do
        # Keep "&" as a connector between names.
        if [[ "$w" == "&" ]]; then
            out+=("&")
            continue
        fi

        lw="${w,,}"
        lw="${lw%\'s}"
        lw="${lw%’s}"
        core="${lw//[^[:alnum:]]/}"

        # Punctuation-only tokens such as "-" are dropped.
        [[ -z "$core" ]] && continue

        # The track's own language label.
        [[ "$own" == *" $core "* ]] && continue

        case "$core" in
            audio|track|cut|commentary|commentaries|commentator|\
            commentators|comments|by|with|featuring|feat|the|\
            forced|default|subtitle|subtitles|sub|subs|pgs|\
            director|directors|cast|producer|producers|writer|writers|\
            screenwriter|screenwriters|filmmaker|filmmakers|composer|\
            composers|cinematographer|cinematographers|editor|editors|\
            sdh|cc|hi|hearing|impaired|deaf|closed|caption|captions)
                continue ;;
        esac

        if [[ "$audio" == "1" ]]; then
            case "$core" in
                dolby|digital|plus|atmos|truehd|dts|hd|ma|hra|x|aac|opus|\
                flac|pcm|vorbis|ac3|eac3|stereo|mono|surround|lossless|\
                mp2|mp3|[0-9]*)
                    continue ;;
            esac
        fi

        out+=("$w")
    done

    # Drop dangling connectors at either end.
    while [[ ${#out[@]} -gt 0 &&
             ( "${out[0],,}" == "and" || "${out[0]}" == "&" ) ]]; do
        out=("${out[@]:1}")
    done
    while [[ ${#out[@]} -gt 0 ]]; do
        w="${out[${#out[@]}-1]}"
        if [[ "${w,,}" == "and" || "$w" == "&" ]]; then
            out=("${out[@]:0:${#out[@]}-1}")
        else
            break
        fi
    done

    printf '%s' "${out[*]:-}"
}

# build_audio_title "<current title>" "<language label>" "<codec label>" \
#                   "<channel label>" [commentary flag 0/1]
#
# The current title is reduced to its "core" by stripping a leading
# language label and trailing codec/channel text (from this family of
# scripts or another tool), so running any script twice, or running the
# scripts in any order, gives the same title.
#
#   * Commentary that carries a name is kept as written:
#       "Commentary by Director Harold Remis"
#           -> "<Lang> Commentary by Director Harold Remis <Codec> <Ch>"
#       "Director Commentary - Harold Remis"
#           -> "<Lang> Director Commentary - Harold Remis <Codec> <Ch>"
#   * Unnamed commentary becomes "<Lang> [Role] Commentary <Codec> <Ch>".
#   * A track flagged as commentary whose title does not say so becomes
#     "<Lang> Commentary[ - <Names>] <Codec> <Ch>".
#   * Everything else becomes "<Lang> <Codec> <Ch>".
build_audio_title() {
    local title="$1" lang_disp="$2" codec_disp="$3" ch_disp="$4"
    local comment_flag="${5:-0}"
    local core pfx alt suffix_re codec_re ch_re names result

    codec_re='(Dolby[[:space:]]+(Digital([[:space:]]+Plus)?|TrueHD)([[:space:]]+Atmos)?|DTS(-HD[[:space:]]+(MA|HRA)|:X)?|AAC|Opus|FLAC|PCM|Vorbis|MP[23])'
    ch_re='(Mono|Stereo|[0-9]+\.[0-9]|[0-9]+ch)'
    suffix_re="^(.*[^[:space:]])[[:space:]]+(${codec_re}([[:space:]]+${ch_re})?|${ch_re})\$"

    core="$(trim_whitespace "$title")"

    shopt -s nocasematch

    pfx="${lang_disp} "
    if [[ "${core,,}" == "${pfx,,}"* ]]; then
        core="$(trim_whitespace "${core:${#pfx}}")"
    elif [[ "$lang_disp" == *" ("* ]]; then
        # e.g. "English (und)": also accept a plain "English " prefix.
        alt="${lang_disp%% (*} "
        if [[ "${core,,}" == "${alt,,}"* ]]; then
            core="$(trim_whitespace "${core:${#alt}}")"
        fi
    fi

    # Strip codec/channel suffixes repeatedly: the pattern is greedy, so
    # "... DTS-HD MA 5.1" loses "5.1" first and "DTS-HD MA" on the next
    # pass. The current codec label is also stripped literally, which
    # covers codec names the pattern does not know.
    while :; do
        if [[ "$core" =~ $suffix_re ]]; then
            core="$(trim_whitespace "${BASH_REMATCH[1]}")"
        elif [[ -n "$codec_disp" && "${core,,}" == *" ${codec_disp,,}" ]]; then
            core="$(trim_whitespace "${core:0:$(( ${#core} - ${#codec_disp} - 1 ))}")"
        else
            break
        fi
    done

    shopt -u nocasematch

    if is_commentary "$core"; then
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp $core $codec_disp $ch_disp"
        else
            result="$lang_disp $(commentary_role_label "$core") $codec_disp $ch_disp"
        fi
    elif [[ "$comment_flag" == "1" ]]; then
        # Flagged as commentary in the file, but the title does not say so.
        names="$(commentary_names "$core" 1 "$lang_disp")"

        if [[ -n "$names" ]]; then
            result="$lang_disp Commentary - $names $codec_disp $ch_disp"
        else
            result="$lang_disp Commentary $codec_disp $ch_disp"
        fi
    else
        result="$lang_disp $codec_disp $ch_disp"
    fi

    trim_whitespace "$result"
}

# build_subtitle_title "<current title>" "<language label>" \
#                      "<hearing impaired flag 0/1>" "<forced flag 0/1>" \
#                      [commentary flag 0/1]
#
#   English
#   English Commentary
#   English Director & Cast Commentary - Harold Remis
#   English SDH
#   English Commentary SDH
#   English (Forced)
build_subtitle_title() {
    local title="$1" lang_disp="$2" hearing="$3" forced="$4"
    local comment_flag="${5:-0}"
    local result names

    if is_commentary "$title" || [[ "$comment_flag" == "1" ]]; then
        result="$lang_disp $(commentary_role_label "$title")"

        names="$(commentary_names "$title" 0 "$lang_disp")"
        if [[ -n "$names" ]]; then
            result+=" - $names"
        fi
    else
        result="$lang_disp"
    fi

    # Preserve SDH/CC/HI designation.
    if is_sdh "$title" "$hearing"; then
        result+=" SDH"
    fi

    if [[ "$forced" == "1" ]]; then
        result+=" (Forced)"
    fi

    trim_whitespace "$result"
}
# <<< TRACK NAMING BLOCK v1 <<<

# True (0) for lossless sources, which never get a bitrate cap.
is_lossless() {
  local codec="$1" profile="$2"
  case "$codec" in
    truehd|mlp|flac|alac|wavpack|tta|pcm_*) return 0 ;;
    dts) [[ "$profile" == *"DTS-HD MA"* ]] && return 0 ;;
  esac
  return 1
}

# Target E-AC-3 bitrate (kbps).
#
# Start from a fixed table by output channel count, then, for lossy
# sources with a known bitrate, cap it at 1.5x the source bitrate rounded
# up to the next standard step. Re-encoding lossy audio at a higher bitrate
# only makes the file bigger without improving quality. The cap can lower
# the table value but never raise it.
#
# Args: out_ch source_bits_per_second lossless(0/1)
eac3_bitrate_k() {
  local out_ch="$1" src_bps="$2" lossless="$3"
  local table src_k cap step chosen

  case "$out_ch" in
    1)     table=128 ;;
    2)     table=224 ;;
    3|4|5) table=384 ;;
    *)     table=640 ;;
  esac

  if (( lossless )) || [[ ! "$src_bps" =~ ^[0-9]+$ ]] || (( src_bps <= 0 )); then
    echo "$table"
    return
  fi

  src_k=$(( src_bps / 1000 ))
  cap=$(( src_k * 3 / 2 ))
  chosen=640
  for step in 96 128 160 192 224 256 320 384 448 512 576 640; do
    if (( step >= cap )); then
      chosen=$step
      break
    fi
  done

  (( chosen > table )) && chosen=$table
  echo "$chosen"
}

print_cmd() {
  printf '   '
  printf '%q ' "$@"
  printf '\n'
}

# Sanity-check the remuxed file before it replaces the original.
verify_output() {
  local src="$1" out="$2" removed="${3:-0}" s o sd od

  s=$("$FFPROBE_BIN" -v error -show_entries stream=index -of csv=p=0 "$src" | wc -l) || return 1
  o=$("$FFPROBE_BIN" -v error -show_entries stream=index -of csv=p=0 "$out" | wc -l) || return 1

  if (( s - removed != o )); then
    echo "   stream count mismatch (source $s, removed $removed, output $o)"
    return 1
  fi

  sd=$("$FFPROBE_BIN" -v error -show_entries format=duration -of csv=p=0 "$src") || return 1
  od=$("$FFPROBE_BIN" -v error -show_entries format=duration -of csv=p=0 "$out") || return 1

  if ! awk -v a="$sd" -v b="$od" \
       'BEGIN { d = a - b; if (d < 0) d = -d; exit !(a != "" && b != "" && d <= 2) }'; then
    echo "   duration mismatch (source ${sd}s, output ${od}s)"
    return 1
  fi

  return 0
}

# Apply collected metadata edits in place.
run_propedit() {
  if (( DRY_RUN )); then
    echo "🏷️  [dry-run] would run:"
    print_cmd "$MKVPROPEDIT_BIN" "$FILE" "${propedit_args[@]}"
    return 0
  fi

  echo "🏷️  Updating metadata in place..."
  "$MKVPROPEDIT_BIN" "$FILE" "${propedit_args[@]}"
  local rc=$?

  if (( rc == 0 )); then
    echo "✅ Metadata updated in place for \"$FILE\"."
    return 0
  elif (( rc == 1 )); then
    echo "⚠️ Metadata updated with warnings for \"$FILE\"."
    return 0
  else
    echo "❌ Error: Metadata update for \"$FILE\" failed."
    return 1
  fi
}

# --- Processing ---
echo "🎬 Processing \"$FILE\""

streams_json=$("$FFPROBE_BIN" -v error -select_streams a \
                -show_entries stream=index,codec_name,profile,channels,bit_rate:stream_tags:stream_disposition \
                -of json "$FILE") || {
  echo "❌ ffprobe failed on \"$FILE\""
  exit 1
}

# One line per audio stream, tab-separated. Every field except the last
# (title) is guaranteed non-empty so `read` cannot collapse columns.
streams_tsv=$(jq -r '
  .streams[]
  | [ (.codec_name // "unknown"),
      (.profile // "-"),
      (.channels // 2),
      (.tags.language // "und"),
      (.bit_rate // .tags.BPS // .tags["BPS-eng"] // "0"),
      (.disposition.default // 0),
      (.disposition.comment // 0),
      (.disposition.visual_impaired // 0),
      ((.tags.title // "") | gsub("[\\t\\r\\n]"; " "))
    ]
  | map(tostring) | join("\t")
' <<<"$streams_json") || {
  echo "❌ Failed to parse ffprobe output"
  exit 1
}

if [[ -z "$streams_tsv" ]]; then
  echo "✅ Skipping \"$FILE\" — no audio tracks."
  exit 0
fi

mapfile -t stream_lines <<<"$streams_tsv"
n=${#stream_lines[@]}

# ------------------------------------------------------------
# Pass 1: read every audio stream into arrays.
# ------------------------------------------------------------
a_codec=(); a_profile=(); a_ch=(); a_lang=(); a_langkey=()
a_bps=(); a_def=(); a_title=(); a_kind=(); a_cflag=()

for ((i = 0; i < n; i++)); do
  IFS=$'\t' read -r codec profile ch lang src_bps def comment_flag visual_flag title <<<"${stream_lines[$i]}"

  lang="${lang,,}"
  [[ -z "$lang" ]] && lang="und"

  if [[ ! "$ch" =~ ^[0-9]+$ ]] || (( ch < 1 )); then
    ch=2
  fi

  [[ "$def" == "1" ]] || def=0
  [[ "$comment_flag" == "1" ]] || comment_flag=0

  # Language key used to match tracks. For an undefined language, a title
  # that names a language is part of the key, so "Japanese 5.1" is not
  # matched with an English track just because both are tagged und.
  # Compare languages by name so equivalent tags match (en / eng / en-US,
  # fr / fre / fra, ...). An undefined tag stays "und".
  langkey="$(language_name "$lang")"
  if [[ "$lang" == "und" ]]; then
    inferred_lang="$(infer_lang_from_title "$title")"
    if [[ -n "$inferred_lang" && "$inferred_lang" != "English" ]]; then
      langkey="und:$inferred_lang"
    fi
  fi

  # Track kind. Commentary and audio-description tracks are never a
  # compatibility track for the main audio, whatever their codec.
  kind="main"
  if [[ "$visual_flag" == "1" ]] ||
     has_word "$title" description || has_word "$title" descriptions ||
     has_word "$title" descriptive; then
    kind="description"
  elif [[ "$comment_flag" == "1" ]] || is_commentary "$title"; then
    kind="commentary"
  fi

  a_codec+=("$codec")
  a_profile+=("$profile")
  a_ch+=("$ch")
  a_lang+=("$lang")
  a_langkey+=("$langkey")
  a_bps+=("$src_bps")
  a_def+=("$def")
  a_title+=("$title")
  a_kind+=("$kind")
  a_cflag+=("$comment_flag")
done

# ------------------------------------------------------------
# Pass 2: find compatibility tracks.
#
# A non-AC-3 track has a compatibility track if the file already contains
# an AC-3/E-AC-3 track with the same language, the same kind (main,
# commentary or audio description),
# and at least as many channels as the converted output would have
# (max 6, because anything larger is downmixed to 5.1).
# ------------------------------------------------------------
compat_of=()
drop=()
drop_count=0

for ((i = 0; i < n; i++)); do
  compat_of[i]=-1
  drop[i]=0

  [[ "${a_codec[i]}" == "ac3" || "${a_codec[i]}" == "eac3" ]] && continue
  [[ "$COMPAT_MODE" == "convert" ]] && continue

  need_ch=${a_ch[i]}
  (( need_ch > 6 )) && need_ch=6

  for ((j = 0; j < n; j++)); do
    [[ "${a_codec[j]}" == "ac3" || "${a_codec[j]}" == "eac3" ]] || continue
    [[ "${a_langkey[j]}" == "${a_langkey[i]}" ]] || continue
    [[ "${a_kind[j]}" == "${a_kind[i]}" ]] || continue
    (( ${a_ch[j]} >= need_ch )) || continue

    compat_of[i]=$j
    break
  done

  if (( compat_of[i] >= 0 )) && [[ "$COMPAT_MODE" == "drop" ]]; then
    drop[i]=1
    drop_count=$((drop_count + 1))
  fi
done

# ------------------------------------------------------------
# Pass 3: output audio index for every kept track. Removing a track
# shifts the indexes of the tracks after it; the remux options and the
# mkvpropedit selectors (which run on the new file) use output indexes.
# ------------------------------------------------------------
out_idx=()
next_out=0
for ((i = 0; i < n; i++)); do
  if (( drop[i] )); then
    out_idx[i]=-1
  else
    out_idx[i]=$next_out
    next_out=$((next_out + 1))
  fi
done

# ------------------------------------------------------------
# Pass 4: build the remux options and metadata edits.
# ------------------------------------------------------------
codec_args=()
map_args=()
propedit_args=()
encoded_any=0          # 1 = a remux is required (conversion or removal)
declare -A default_set=()

for ((i = 0; i < n; i++)); do
  codec="${a_codec[i]}"
  profile="${a_profile[i]}"
  ch="${a_ch[i]}"
  lang="${a_lang[i]}"
  src_bps="${a_bps[i]}"
  title="${a_title[i]}"
  idx="${out_idx[i]}"
  compat="${compat_of[i]}"

  # --- Removed: a compatibility track already covers this one ---
  if (( drop[i] )); then
    note=""
    [[ "$profile" == *Atmos* ]] && note=" (Atmos is not preserved)"
    echo "🗑️  Track $i: $codec ${ch}ch${note} — compatible ${a_codec[compat]} ${a_ch[compat]}ch track $compat already present; removing instead of converting."

    map_args+=(-map "-0:a:$i")
    encoded_any=1

    # If the removed track was the default audio track and its
    # compatibility track was not, hand the flag over.
    if (( ${a_def[i]} == 1 )) && (( ${a_def[compat]} != 1 )) && [[ -z "${default_set[$compat]:-}" ]]; then
      default_set[$compat]=1
      codec_args+=("-disposition:a:${out_idx[compat]}" "+default")
      echo "   ⭐ Track $compat becomes the default audio track."
    fi

    continue
  fi

  # --- Kept as-is: compatibility track exists, mode "keep" ---
  if (( compat >= 0 )) && [[ "$COMPAT_MODE" == "keep" ]]; then
    echo "⏭️  Track $i: $codec ${ch}ch — compatible ${a_codec[compat]} track $compat already present; leaving this track untouched."
    codec_args+=("-c:a:$idx" "copy")
    continue
  fi

  # Language label: the track's language name, or UND_LABEL
  # ("English (und)") for an undefined language; the tag is never changed.
  # TL_FOREIGN = undefined language, but the title names another language.
  old_title="$(trim_whitespace "$title")"
  resolve_track_language "$lang" "$old_title"
  und_foreign=$TL_FOREIGN
  inferred_lang="$TL_INFERRED"
  language_display="$TL_DISPLAY"
  cflag="${a_cflag[i]}"

  # Codec label of the track as it will be in the output file: its own for
  # AC-3 / E-AC-3, E-AC-3 for anything that is converted.
  if [[ "$codec" == "ac3" || "$codec" == "eac3" ]]; then
    codec_label="$(audio_codec_display "$codec" "$profile")"
  else
    codec_label="$(audio_codec_display eac3 "")"
  fi

  is_atmos=0
  [[ "$codec_label" == *Atmos* ]] && is_atmos=1

  if [[ "$codec" == "ac3" || "$codec" == "eac3" ]]; then
    # ------------------------------------------------------------
    # Already AC-3 / E-AC-3: never re-encode. Metadata only, in place.
    # ------------------------------------------------------------
    track_edits=()

    if (( und_foreign )); then
      # Undefined language, but the title names another language: do not
      # call it English. Leave the track completely alone.
      echo "ℹ️  Track $i: language undefined, title \"$title\" says $inferred_lang — leaving metadata alone."
    else
      channel_display=$(channel_name "$ch")
      new_title=$(build_audio_title "$old_title" "$language_display" "$codec_label" "$channel_display" "$cflag")

      if [[ "$old_title" != "$new_title" ]]; then
        echo "🏷️  Track $i title -> \"$new_title\""
        (( is_atmos == 1 )) && echo "   🔊 Dolby Atmos detected"
        track_edits+=(--set "name=$new_title")
      fi
    fi

    if (( ${#track_edits[@]} > 0 )); then
      propedit_args+=(--edit "track:a$((idx + 1))" "${track_edits[@]}")
    fi

    # Explicit per-track copy (avoids overlapping -c options in the remux).
    codec_args+=("-c:a:$idx" "copy")
  else
    # ------------------------------------------------------------
    # Anything else: convert to E-AC-3, downmixing to 5.1 if needed.
    # ------------------------------------------------------------
    out_ch=$ch
    downmix=0
    if (( ch > 6 )); then
      out_ch=6
      downmix=1
    fi

    lossless=0
    is_lossless "$codec" "$profile" && lossless=1
    target_bitrate="$(eac3_bitrate_k "$out_ch" "$src_bps" "$lossless")k"
    channel_display=$(channel_name "$out_ch")
    new_title=$(build_audio_title "$old_title" "$language_display" "$codec_label" "$channel_display" "$cflag")

    if (( downmix )); then
      echo "🎧 Track $i: $codec, $ch channels — converting to E-AC3 5.1 (downmix) at ${target_bitrate}."
    else
      echo "🎧 Track $i: $codec, $ch channels — converting to E-AC3 at ${target_bitrate}."
    fi

    if (( und_foreign )); then
      echo "ℹ️  Track $i: language undefined, title says $inferred_lang — titled \"$new_title\" (tag left as und)."
    fi

    codec_args+=(
      "-c:a:$idx" "eac3"
      "-b:a:$idx" "$target_bitrate"
      "-metadata:s:a:$idx" "title=$new_title"
    )

    if (( downmix )); then
      codec_args+=("-ac:a:$idx" "6")
    fi

    encoded_any=1
  fi
done

# --- Apply changes ---
if (( encoded_any == 1 )); then
  # A remux is required. Video, subtitles, attachments, data and untouched
  # audio tracks are stream-copied; only the tracks identified above are
  # encoded.
  dir=$(dirname -- "$FILE")
  ffmpeg_cmd=(
    "$FFMPEG_BIN" -hide_banner -loglevel warning -stats -nostdin -y
    -i "$FILE"
    -map 0 ${map_args[@]+"${map_args[@]}"}
    -c:v copy -c:s copy -c:t copy -c:d copy
    "${codec_args[@]}"
    -f matroska
  )

  if (( DRY_RUN )); then
    echo "🔄 [dry-run] would run:"
    print_cmd "${ffmpeg_cmd[@]}" "<temp file in $dir>"
    if (( ${#propedit_args[@]} > 0 )); then
      run_propedit
    fi
    exit 0
  fi

  # A remux needs roughly the size of the file in free space.
  need=$(stat -c %s -- "$FILE")
  avail=$(df --output=avail -B1 -- "$dir" | tail -n 1 | tr -d ' ')
  if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < need )); then
    echo "❌ Not enough free space in \"$dir\" for the remux (need ~$((need / 1048576)) MiB)."
    exit 1
  fi

  newfile=$(mktemp --suffix=.mkv "$dir/.eac3convert.XXXXXX") || {
    echo "❌ Could not create temp file in \"$dir\""
    exit 1
  }

  echo "🔄 Converting audio and writing updated file..."

  if ! "${ffmpeg_cmd[@]}" "$newfile"; then
    echo "❌ Error: Processing \"$FILE\" failed. Keeping original."
    exit 1
  fi

  if ! verify_output "$FILE" "$newfile" "$drop_count"; then
    echo "❌ Error: Output verification failed. Keeping original."
    exit 1
  fi

  mv -f -- "$newfile" "$FILE"
  newfile=""
  echo "✅ Converted and updated \"$FILE\"."

  # Metadata fixes for the untouched AC-3/E-AC-3 tracks. Audio track
  # order is preserved by the remux, so the a1, a2... selectors still match.
  if (( ${#propedit_args[@]} > 0 )); then
    run_propedit || exit 1
  fi

  exit 0

elif (( ${#propedit_args[@]} > 0 )); then
  # No conversion needed. mkvpropedit edits the Matroska headers in place,
  # so the file is not rebuilt.
  run_propedit || exit 1
  exit 0

else
  echo "✅ Skipping \"$FILE\" — nothing to change."
  exit 0
fi
