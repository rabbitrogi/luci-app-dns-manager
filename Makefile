include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-dns-manager
PKG_VERSION:=0.3.0
PKG_RELEASE:=3

LUCI_TITLE:=LuCI support for DNS Manager (dnscrypt-proxy + AdGuardHome)
LUCI_DESCRIPTION:=Unified DNS management: dnscrypt-proxy forwarding rules, AdGuardHome cache warmup, China domain list update.
LUCI_DEPENDS:=+dnscrypt-proxy2 +adguardhome +curl +bind-dig +ucode +ucode-mod-fs +jshn
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

define Package/$(PKG_NAME)/conffiles
/etc/config/dns-manager
/etc/dns-manager/custom-chinalist.txt
/etc/dns-manager/agh.password
endef

# call BuildPackage - OpenWrt buildroot signature
