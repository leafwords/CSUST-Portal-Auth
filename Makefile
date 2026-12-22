include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-campus-portal
PKG_VERSION:=1.5.0
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_MAINTAINER:=Codex

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-campus-portal
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=Campus ePortal auto login
  PKGARCH:=all
  DEPENDS:=+luci-base +ucode +ucode-mod-fs +curl
endef

define Package/luci-app-campus-portal/description
 Lightweight ePortal campus network auto-login service with automatic WAN IP,
 WAN MAC detection, fast ICMP keepalive, in-place DHCP recovery, optional
 dual-WAN sticky load balancing with graceful drain, configurable device-MAC
 guard, speedtest-based weight tuning, and a LuCI page.
endef

define Package/luci-app-campus-portal/conffiles
/etc/config/campus_portal
endef

define Build/Compile
endef

define Package/luci-app-campus-portal/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/etc/config/campus_portal $(1)/etc/config/campus_portal
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/etc/init.d/campus-portal $(1)/etc/init.d/campus-portal
	$(INSTALL_BIN) ./files/etc/init.d/campus-portal-wan2 $(1)/etc/init.d/campus-portal-wan2
	$(INSTALL_BIN) ./files/etc/init.d/dualwan-device-guard $(1)/etc/init.d/dualwan-device-guard
	$(INSTALL_DIR) $(1)/etc/hotplug.d/iface
	$(INSTALL_BIN) ./files/etc/hotplug.d/iface/95-campus-portal $(1)/etc/hotplug.d/iface/95-campus-portal
	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) ./files/usr/libexec/campus-portal.uc $(1)/usr/libexec/campus-portal.uc
	$(INSTALL_BIN) ./files/usr/libexec/campus-portal-wan2.sh $(1)/usr/libexec/campus-portal-wan2.sh
	$(INSTALL_BIN) ./files/usr/libexec/dualwan-lb.sh $(1)/usr/libexec/dualwan-lb.sh
	$(INSTALL_BIN) ./files/usr/libexec/dualwan-device-guard.sh $(1)/usr/libexec/dualwan-device-guard.sh
	$(INSTALL_BIN) ./files/usr/libexec/dualwan-speedtest.sh $(1)/usr/libexec/dualwan-speedtest.sh
	$(INSTALL_BIN) ./files/usr/libexec/dualwan-setup-iface.sh $(1)/usr/libexec/dualwan-setup-iface.sh
	$(INSTALL_DIR) $(1)/usr/libexec/rpcd
	$(INSTALL_BIN) ./files/usr/libexec/rpcd/campus_portal $(1)/usr/libexec/rpcd/campus_portal
	$(INSTALL_DIR) $(1)/usr/share/luci/menu.d
	$(INSTALL_DATA) ./files/usr/share/luci/menu.d/luci-app-campus-portal.json $(1)/usr/share/luci/menu.d/luci-app-campus-portal.json
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./files/usr/share/rpcd/acl.d/luci-app-campus-portal.json $(1)/usr/share/rpcd/acl.d/luci-app-campus-portal.json
	$(INSTALL_DIR) $(1)/www/luci-static/resources/view/services
	$(INSTALL_DATA) ./files/www/luci-static/resources/view/services/campus-portal-v3.js $(1)/www/luci-static/resources/view/services/campus-portal-v3.js
endef

define Package/luci-app-campus-portal/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	/etc/init.d/rpcd reload >/dev/null 2>&1 || true
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null || true
}
exit 0
endef

$(eval $(call BuildPackage,luci-app-campus-portal))
