# SPDX-License-Identifier: Apache-2.0
#
# Helper of luci-app-isp-tester: counts lost MPEG-TS packets (picture
# errors) of the IPTV stream continuously and reads the channel names.
# Built per architecture; luci-app-isp-tester itself stays architecture-
# independent and works without it (picture quality and names then off).

include $(TOPDIR)/rules.mk

PKG_NAME:=isp-tester-tsmon
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Matt <matt400@users.noreply.github.com>

include $(INCLUDE_DIR)/package.mk

define Package/isp-tester-tsmon
  SECTION:=net
  CATEGORY:=Network
  TITLE:=IPTV picture quality counter for luci-app-isp-tester
endef

define Package/isp-tester-tsmon/description
  Listens on the IPTV port with a kernel filter (only the IPTV multicast)
  and counts MPEG-TS continuity errors, transport errors, RTP gaps and
  pauses of every multicast group, continuously and without storing
  packets. Also reads the channel names (DVB SDT), the operator's IGMP
  queries and the decoders' own IGMP reports and leaves, and writes the
  bridge's per-VLAN counters once a second (netlink, no bridge process).
  isp-tester-igmp, started only by hand from the IPTV test, joins and
  leaves a test channel and measures how the operator reacts; for a failure
  brought about by hand it makes the operator ask about the channel watched.
  isp-tester-loop, started only by hand or in a complete silence, puts the
  operator's port into loopback for a moment: the router or what is behind it?
  /usr/share/isp-tester/cases holds 14 made-up recordings (40 kB) with a known
  answer, for the self-check of the Tests tab.
  Used by luci-app-isp-tester.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Compile
	$(TARGET_CC) $(TARGET_CPPFLAGS) $(TARGET_CFLAGS) -Wall -Wextra \
		-o $(PKG_BUILD_DIR)/isp-tester-tsmon $(PKG_BUILD_DIR)/tsmon.c $(TARGET_LDFLAGS)
	$(TARGET_CC) $(TARGET_CPPFLAGS) $(TARGET_CFLAGS) -Wall -Wextra \
		-o $(PKG_BUILD_DIR)/isp-tester-igmp $(PKG_BUILD_DIR)/igmp.c $(TARGET_LDFLAGS)
	$(TARGET_CC) $(TARGET_CPPFLAGS) $(TARGET_CFLAGS) -Wall -Wextra \
		-o $(PKG_BUILD_DIR)/isp-tester-loop $(PKG_BUILD_DIR)/loop.c $(TARGET_LDFLAGS)
endef

define Package/isp-tester-tsmon/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/isp-tester-tsmon $(1)/usr/sbin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/isp-tester-igmp $(1)/usr/sbin/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/isp-tester-loop $(1)/usr/sbin/
	$(INSTALL_DIR) $(1)/usr/share/isp-tester/cases
	$(INSTALL_DATA) ./cases/* $(1)/usr/share/isp-tester/cases/
endef

$(eval $(call BuildPackage,isp-tester-tsmon))
