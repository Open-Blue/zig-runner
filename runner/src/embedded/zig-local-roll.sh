owner=$3 nonce=$4 unheld=$5
cd "$1" || exit 0
own() { [ -z "$owner" ] || chown -h "$owner" "$@"; }
gens() { ls -d gen-* 2>/dev/null | sed -n 's/^gen-\([0-9][0-9]*\)$/\1/p' | sort -n; }
point() {
	ln -s "gen-$1" ".current-$nonce" && own "gen-$1" ".current-$nonce" &&
		mv -T ".current-$nonce" current
}
if [ -L current ]; then
	n=$(readlink current)
	n=${n#gen-}
else
	m=$(gens | tail -n 1)
	n=$((${m:--1} + 1))
	if [ -d current ]; then mv -T current "gen-$n"; else mkdir "gen-$n"; fi
	point "$n" || exit 0
	rm -rf c h o tmp z
fi
case $n in '' | *[!0-9]*) exit 0 ;; esac
if [ "$(du -sk "gen-$n" | cut -f1)" -gt "$2" ] && mkdir "gen-$((n + 1))"; then
	point "$((n + 1))" && n=$((n + 1))
fi
for k in $(gens); do
	[ "$k" -lt "$n" ] || break
	case $unheld in *" $k "*) rm -rf "gen-$k" ;; esac
done
readlink current
