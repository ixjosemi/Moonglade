#!/bin/sh
# Assemble the published site into _site/.
#
#   ./scripts/build-site.sh
#   python3 -m http.server -d _site 8000    # preview at localhost:8000
#
# The site is gathered from files that live elsewhere in the repo, never copied
# by hand: the page, the app icon it uses as its favicon, the hero photograph,
# the social card a pasted link unfurls into, the agent brand marks the app
# itself renders in a session row, the captures of the app it shows, the
# recording of it and its posters, the remote
# installer served at /install so the curl command can name this domain instead
# of a release asset URL, and the CNAME. The installer has exactly one source of
# truth, scripts/install-remote.sh, and this is where it is published from.
set -eu

cd "$(dirname "$0")/.."

output="_site"
/bin/rm -rf "$output"
/bin/mkdir -p "$output"

# The page names the current release, and config/Info.plist is the only record
# of it, so the number is written in here rather than typed into the page,
# where it went two releases stale before anyone noticed.
version=$(/usr/bin/sed -n '/<key>CFBundleShortVersionString<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' config/Info.plist)
case "$version" in
    '' | *[!0-9.]*)
        /usr/bin/printf 'no CFBundleShortVersionString in config/Info.plist\n' >&2
        exit 1
        ;;
esac
# The source page explains itself in comments, which is worth reading and not
# worth shipping: about a third of the file, in the render-blocking HTML. A
# comment that owns its lines takes them along; one inside a line leaves the
# whitespace around it alone, because between two inline elements that
# whitespace is a space the reader sees. CSS comments are only looked for inside
# <style> blocks: in a script, /* is as likely to be part of a string or a glob.
/usr/bin/sed "s/__VERSION__/$version/g" docs/index.html |
    /usr/bin/perl -0pe '
        s{^[ \t]*<!--(?:(?!-->).)*-->[ \t]*\n}{}gms;
        s{<!--(?:(?!-->).)*-->}{}gs;
        s{(<style\b[^>]*>)(.*?)(</style>)}{
            my ($open, $css, $close) = ($1, $2, $3);
            $css =~ s{^[ \t]*/\*(?:(?!\*/).)*\*/[ \t]*\n}{}gms;
            $css =~ s{/\*(?:(?!\*/).)*\*/}{}gs;
            "$open$css$close";
        }gse;
    ' > "$output/index.html"
/bin/cp assets/icon.svg "$output/icon.svg"
/bin/cp assets/hero-moonglade.webp "$output/hero-moonglade.webp"
# The social card. Committed rather than rendered here, because the render
# wants librsvg and ImageMagick and the deploy runner has neither; regenerate
# it with ./scripts/make-og.sh whenever the banner changes.
/bin/cp assets/og.jpg "$output/og.jpg"

# Straight out of the app's own bundle, never a second copy: the page shows an
# agent with the same mark the panel draws next to a live session. The whole
# directory, so a newly supported agent's icon is publishable without touching
# this script.
/bin/cp -R Sources/MoongladeCore/Resources/icons "$output/icons"
# The panel and the bar the page shows are screenshots of the app, the same
# files the README banner embeds; scripts/make-banner-captures.sh writes them.
/bin/cp -R assets/captures "$output/captures"
# The recording of the app in demo mode, a wide cut and a square one for phones,
# each with its poster. Encoded from the demo's own master; see AGENTS.md.
/bin/cp -R assets/demo "$output/demo"
/bin/cp scripts/install-remote.sh "$output/install"

# Branch-based publishing reads the custom domain from a CNAME file at the site
# root; the workflow deployment this site uses takes it from the repository's
# Pages settings and ignores the file. It is still published, so the domain is
# written down in the repository next to the page it names.
if [ -f docs/CNAME ]; then
    /bin/cp docs/CNAME "$output/CNAME"
fi

# Jekyll would otherwise try to process the tree and drop anything it does not
# recognise as a page.
/usr/bin/touch "$output/.nojekyll"

/usr/bin/printf 'Built %s\n' "$output"
