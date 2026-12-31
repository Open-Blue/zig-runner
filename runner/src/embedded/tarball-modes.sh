if command -v find >/dev/null; then
	find . -type d ! -perm -700 -exec chmod u+rwx {} \;
	find . -type d -exec chmod 755 {} +
	find . -type f -perm -100 -exec chmod 755 {} +
	find . -type f ! -perm -100 -exec chmod 644 {} +
else
	chmod -R a=rX,u+w .
fi
