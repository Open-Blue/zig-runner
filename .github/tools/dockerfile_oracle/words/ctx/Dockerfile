ARG REPO=alpine
ARG REF="${REPO}:3.24"
FROM ${REF}@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS base
ENV S="a  b" V=1.2.3-rc.1 LIB=/usr/local/lib/x.so EMPTY= Q='$S "q"'
ENV X=env
ARG X=arg NONE
ENV A=$S B="$S" C='$S' D=a\ b E=\$S F="\d\$" G=$Q
ENV LEGACY  "q" $S  end
ENV H=${NONE-unset} I=${EMPTY:-$V} J=${EMPTY-set} K=${S:+${V}} L=${EMPTY:-"x y"}
ENV M=${V%-*} N=${V%%.*} O=${LIB##*/} P=${LIB#*/} R=${LIB/lib/LIB} T=${LIB//\//_} U=${V/.*/!}
LABEL one=$S "two  words"="$V" three='$V'
RUN echo "$X|$S|${NONE-unset}" > /vars; env | grep -v ^HOSTNAME= | sort >> /vars
RUN echo a\
  b >> /vars; echo c  \
# dropped

    d >> /vars; \
	printf 'tab\n' >> /vars
RUN echo 'one \\' >> /vars
ARG INHERITED=$S
FROM base
RUN echo "$INHERITED|$X" >> /vars
WORKDIR "/w x/$V"
RUN pwd >> /vars
COPY --chown="0:0" f "/copied/$V"
COPY ["f", "/json/$S/"]
COPY <<EOF /heredoc
a\tb "$X" 'q' \$X \\ ${V%-*}
EOF
COPY <<'EOF' /raw
a\tb "$X"
EOF
ENV PORTS="7000-7002 81"
EXPOSE $PORTS 80/TCP 80/udp 127.0.0.1:9000:90
VOLUME /data "/logs" $PORTS-x
VOLUME ["/a b", "/data"]
STOPSIGNAL ${NONE:-SIGINT}
USER "nobody"
