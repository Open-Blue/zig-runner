if command -v find >/dev/null; then
	find . -exec touch -h {} +
else
	zr_stamp() {
		touch -c -h . ./* ./.[!.]* ./..?*
		for d in ./* ./.[!.]* ./..?*; do
			if [ -d "$d" ] && [ ! -L "$d" ]; then (cd "$d" && zr_stamp); fi
		done
	}
	zr_stamp
fi
