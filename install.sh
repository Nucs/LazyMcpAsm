#!/bin/sh
# install.sh - installs or updates lazymcp on Linux and macOS, for the current user.
#
#   curl -fsSL https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/Nucs/LazyMcpAsm/main/install.sh | sh -s -- --version 0.4.0
#   ./install.sh --file src/LazyMcpAsm/bin/Release/freestanding/linux-x64/lazymcp
#
#   --version V   a release such as 0.4.0, from which on there are programs for Linux and macOS; the latest without it
#   --folder F    where lazymcp goes; ~/.local/bin without it. Your MCP clients' settings name this path, so keep it
#   --file F      a lazymcp you built yourself, to be installed the same way instead of a download
#
# Downloads the program for this system and processor from a GitHub release, checks it against the release's SHA-256, and
# puts it into the folder. Nothing else is touched: no PATH, no shell profile, no MCP client's settings. Copies that are
# running go on with the old file, and new ones get the new one. Needs sh, curl or wget, and sha256sum or shasum.
# Ends with code 1 and says why when something is missing or the download is damaged; what was installed is still in place
# then.

set -eu

# Everything is in functions that the last line starts: a script that arrives cut off then does nothing at all.

# fail TEXT - says why nothing was installed, and ends.
fail() {
    echo "lazymcp was not installed: $1" >&2
    exit 1
}

# fetch ADDRESS FILE - downloads one file. Fails when the server does not have it.
fetch() {
    if command -v curl > /dev/null; then
        curl -fsSL --retry 3 -o "$2" "$1"
    elif command -v wget > /dev/null; then
        wget -q -O "$2" "$1"
    else
        fail "it takes curl or wget to download it"
    fi
}

# sum_of FILE - prints a file's SHA-256 in lower case.
sum_of() {
    if command -v sha256sum > /dev/null; then
        sha256sum < "$1" | cut -d ' ' -f 1
    elif command -v shasum > /dev/null; then
        shasum -a 256 < "$1" | cut -d ' ' -f 1
    else
        fail "it takes sha256sum or shasum to check the download"
    fi
}

# platform - prints the name of this system and processor as the release's files have it.
platform() {
    case "$(uname -s)" in
        Linux) system=linux ;;
        Darwin) system=osx ;;
        *) fail "there is no program for $(uname -s). On Windows, use install.ps1" ;;
    esac
    case "$(uname -m)" in
        x86_64 | amd64) processor=x64 ;;
        aarch64 | arm64) processor=arm64 ;;
        *) fail "there is no program for a processor of the kind $(uname -m)" ;;
    esac
    # A shell that runs under Rosetta says x86_64 on Apple silicon.
    if [ "$system" = osx ] && [ "$(sysctl -n hw.optional.arm64 2> /dev/null || echo 0)" = 1 ]; then
        processor=arm64
    fi
    echo "$system-$processor"
}

# main [OPTION VALUE ...] - see the head of this file.
main() {
    version=latest
    folder="$HOME/.local/bin"
    file=
    while [ $# -gt 0 ]; do
        [ $# -ge 2 ] || fail "the option $1 needs a value"
        case "$1" in
            --version) version=$2 ;;
            --folder) folder=$2 ;;
            --file) file=$2 ;;
            *) fail "unknown option $1" ;;
        esac
        shift 2
    done

    mkdir -p "$folder"
    # In the same folder: only within one file system does the new file take the old one's place in one step.
    new=$(mktemp "$folder/.lazymcp.XXXXXX")
    trap 'rm -f "$new" "$new.sha256"' EXIT
    if [ -n "$file" ]; then
        cp "$file" "$new"
    else
        name=lazymcp-$(platform)
        # Plain links, not GitHub's API: that answers 60 anonymous questions an hour for a whole office behind one address.
        if [ "$version" = latest ]; then release=latest/download; else release=download/v${version#v}; fi
        from=https://github.com/Nucs/LazyMcpAsm/releases/$release/$name
        fetch "$from" "$new" || fail "could not download $from"
        fetch "$from.sha256" "$new.sha256" || fail "could not download $from.sha256"
        [ "$(sum_of "$new")" = "$(cut -d ' ' -f 1 < "$new.sha256")" ] ||
            fail "the download is damaged: its SHA-256 is not the one of the release. Run the script again"
    fi

    chmod 755 "$new"
    installed=$("$new" --version) || fail "the program does not run on this computer"
    if [ -f "$folder/lazymcp" ] && [ "$(sum_of "$folder/lazymcp")" = "$(sum_of "$new")" ]; then
        echo "$installed already installed: $folder/lazymcp"
    else
        mv -f "$new" "$folder/lazymcp"
        echo "$installed installed: $folder/lazymcp"
    fi
}

main "$@"
