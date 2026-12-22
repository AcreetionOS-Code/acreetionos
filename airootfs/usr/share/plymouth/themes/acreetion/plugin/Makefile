# Build the acreetion-video plymouth splash plugin.
#
# Run from customize_airootfs.sh inside the ISO chroot so the plugin is
# linked against the exact plymouth / ffmpeg libs shipped in the live
# system (a prebuilt .so in the repo would break when libavcodec bumps).
#
# DESTDIR is the chroot root during the build; empty builds to /.
CC      ?= gcc
DESTDIR ?=
PLUGIN_DIR = $(DESTDIR)/usr/lib/plymouth
CFLAGS  ?= -O2 -g
CFLAGS  += -fPIC -Wall -Wextra -Wno-unused-parameter
LIBS    := $(shell pkg-config --libs ply-splash-core libavformat libavcodec libavutil libswscale) -lm
TARGET   = $(PLUGIN_DIR)/acreetion-video.so

.PHONY: all install clean

all: $(TARGET)

$(TARGET): acreetion-video.c
	install -d $(PLUGIN_DIR)
	$(CC) $(CFLAGS) $(shell pkg-config --cflags ply-splash-core libavformat libavcodec libavutil libswscale) \
		-shared -o $@ $< $(LIBS)

install: $(TARGET)

clean:
	rm -f $(TARGET) acreetion-video.so
