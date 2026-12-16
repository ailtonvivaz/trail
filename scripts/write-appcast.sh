#!/usr/bin/env bash
# Writes the Sparkle appcast (one item) with the release notes of the version in its <description>.
#
# Usage: write-appcast.sh <out.xml>
# Env:   VERSION, REPOSITORY (owner/name), MINIMUM_SYSTEM (e.g. 26.3), ATTRIBUTES (sign_update's
#        `sparkle:edSignature="…" length="…"`), NOTES_FILE (Markdown), PUB_DATE (optional, RFC 822)
set -euo pipefail

out="${1:?usage: write-appcast.sh <out.xml>}"
: "${VERSION:?}" "${REPOSITORY:?}" "${MINIMUM_SYSTEM:?}" "${ATTRIBUTES:?}" "${NOTES_FILE:?}"
pub_date="${PUB_DATE:-$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')}"

[[ -s "$NOTES_FILE" ]] || { echo "Release notes $NOTES_FILE are missing or empty." >&2; exit 1; }
# The notes sit in a CDATA section: its terminator would end it early.
if grep -q ']]>' "$NOTES_FILE"; then
  echo "Release notes $NOTES_FILE contain ']]>', which cannot go in the appcast." >&2
  exit 1
fi

url="https://github.com/$REPOSITORY/releases/download/v$VERSION/Trail-$VERSION.dmg"
{
  cat <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Trail</title>
    <item>
      <title>Trail $VERSION</title>
      <pubDate>$pub_date</pubDate>
      <sparkle:version>$VERSION</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$MINIMUM_SYSTEM</sparkle:minimumSystemVersion>
      <link>https://github.com/$REPOSITORY/releases/tag/v$VERSION</link>
      <description sparkle:format="markdown"><![CDATA[
XML
  cat "$NOTES_FILE"
  cat <<XML

]]></description>
      <enclosure url="$url" type="application/octet-stream" $ATTRIBUTES />
    </item>
  </channel>
</rss>
XML
} >"$out"
python3 -I -c 'import sys, xml.etree.ElementTree as ET; ET.parse(sys.argv[1])' "$out"
