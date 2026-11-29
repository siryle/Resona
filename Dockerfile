FROM --platform=$BUILDPLATFORM golang:1.27.3-alpine AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod go.sum VERSION.json version.go ./
COPY vendor ./vendor
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH GOPROXY=off GOSUMDB=off go build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o /out/resona ./cmd/resona

# Resona only needs ffprobe metadata, cover art decoding and lossless tag remuxing.
# Alpine's prebuilt ffmpeg package drags in ~140 MB of video codec libraries
# (x265, aom, SVT-AV1, vulkan, ...), so build an audio-only FFmpeg instead.
FROM alpine:3.23 AS ffmpeg
ARG FFMPEG_VERSION=8.0.1
ARG FFMPEG_SHA256=05ee0b03119b45c0bdb4df654b96802e909e0a752f72e4fe3794f487229e5a41
RUN apk add --no-cache build-base curl linux-headers nasm openssl-dev pkgconf xz zlib-dev
WORKDIR /src
RUN set -e; \
    audio="aac aac_latm ac3 alac ape als amrnb amrwb atrac1 atrac3 atrac3al atrac3p atrac9 cook dca eac3 flac \
           g723_1 gsm gsm_ms hca imc mace3 mace6 mlp mp1 mp2 mp3 mpc7 mpc8 opus qdm2 qdmc qoa ra_144 ra_288 \
           ralf s302m shorten sipr speex tak truehd tta twinvq vorbis wavpack wmalossless wmapro wmav1 wmav2 \
           wmavoice"; \
    curl -fsSL -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"; \
    echo "$FFMPEG_SHA256  ffmpeg.tar.xz" | sha256sum -c -; \
    tar -xJf ffmpeg.tar.xz; \
    cd "ffmpeg-$FFMPEG_VERSION"; \
    sample_formats="$(./configure --list-decoders | tr -s ' \n' '\n' | grep -E '^(pcm|adpcm|dsd)_' | paste -sd, -)"; \
    ./configure --prefix=/opt/ffmpeg --enable-rpath \
      --disable-everything --disable-autodetect --disable-doc --disable-debug --disable-avdevice \
      --enable-shared --disable-static --enable-zlib --enable-openssl \
      --enable-decoder="$(echo $audio | tr -s ' \n' ','),$sample_formats,bmp,gif,mjpeg,mjpegb,png,tiff,webp" \
      --enable-encoder=bmp,mjpeg,png \
      --enable-demuxer=aac,ac3,ac4,aiff,amr,ape,asf,au,caf,dsf,dts,eac3,ffmetadata,flac,hls,matroska,mov,mp3,mpc,mpc8,mpegts,ogg,tak,tta,wav,wv \
      --enable-muxer=adts,aiff,asf,au,caf,ffmetadata,flac,image2,ipod,matroska,mov,mp3,mp4,ogg,opus,tta,wav,wv \
      --enable-parser=aac,aac_latm,ac3,dca,flac,mpegaudio,opus,vorbis \
      --enable-bsf=aac_adtstoasc,dca_core,extract_extradata,mov2textsub,text2movsub,truehd_core \
      --enable-filter=aformat,anull,aresample,crop,format,null,scale \
      --enable-protocol=cache,crypto,file,http,https,pipe,tcp,tls,udp; \
    make -j"$(nproc)"; \
    make install; \
    mkdir -p /opt/ffmpeg/licenses; \
    cp COPYING.LGPLv2.1 LICENSE.md /opt/ffmpeg/licenses/; \
    rm -rf /opt/ffmpeg/include /opt/ffmpeg/lib/pkgconfig /opt/ffmpeg/share

FROM alpine:3.23
COPY --from=ffmpeg /opt/ffmpeg /opt/ffmpeg
COPY --from=build /out/resona /usr/local/bin/resona
COPY LICENSE THIRD_PARTY.md /usr/share/licenses/resona/
COPY docs/licenses/sqlite.txt /usr/share/licenses/resona/SQLITE-LICENSES.txt
COPY vendor/github.com/amarnathcjd/gogram/LICENSE /usr/share/licenses/gogram/LICENSE
COPY vendor/github.com/skip2/go-qrcode/LICENSE /usr/share/licenses/go-qrcode/LICENSE
COPY --from=ffmpeg /opt/ffmpeg/licenses/COPYING.LGPLv2.1 /usr/share/licenses/resona/FFMPEG-LGPL-2.1.txt
COPY --from=ffmpeg /opt/ffmpeg/licenses/LICENSE.md /usr/share/licenses/resona/FFMPEG-LICENSE.txt
RUN apk add --no-cache ca-certificates libssl3 tzdata zlib && \
    rm -rf /opt/ffmpeg/licenses && \
    ln -s /opt/ffmpeg/bin/ffmpeg /opt/ffmpeg/bin/ffprobe /usr/local/bin/ && \
    addgroup -g 10001 resona && adduser -D -u 10001 -G resona resona && \
    mkdir -p /data /music/inbox /music/library && chown -R resona:resona /data /music && chmod -R 777 /music
ENV LISTEN_ADDR=:8080 DATA_PATH=/data INBOX_PATH=/music/inbox LIBRARY_PATH=/music/library
USER 10001:10001
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s \
    CMD wget -q -O /dev/null http://127.0.0.1:8080/healthz || exit 1
ENTRYPOINT ["/usr/local/bin/resona"]
