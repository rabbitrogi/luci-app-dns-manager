include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-dns-manager
PKG_VERSION:=0.6.0
PKG_RELEASE:=12

LUCI_TITLE:=LuCI support for DNS Manager (dnscrypt-proxy + AdGuardHome, split by AdGuardHome or dnssplitter-ng)
LUCI_DESCRIPTION:=Unified DNS management: China split routing either by AdGuardHome (per-domain upstream file) or by the dnssplitter-ng package (mosdns forwarder), dnscrypt-proxy encrypted upstream, cache warmup, China domain list update.
LUCI_DEPENDS:=+dnscrypt-proxy2 +adguardhome +curl +bind-dig +ucode +ucode-mod-fs +jshn
LUCI_PKGARCH:=all

include $(TOPDIR)/feeds/luci/luci.mk

define Package/$(PKG_NAME)/conffiles
/etc/config/dns-manager
/etc/dns-manager/custom-chinalist.txt
/etc/dns-manager/agh.password
endef

# call BuildPackage - OpenWrt buildroot signature
