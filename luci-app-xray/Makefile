include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-xray
PKG_VERSION:=0.2.0
PKG_LICENSE:=Apache-2.0

LUCI_TITLE:=LuCI app for Xray: profiles, inbound/outbound constructors, subscriptions
LUCI_DESCRIPTION:=Full LuCI UI for xray-core: multiple xray profiles with inbound and outbound constructors, a subscription outbound type bound to managed subscriptions (per-subscription fetch with HWID header support), merged single-instance config generation validated with "xray run -test" before start.
LUCI_DEPENDS:=+luci-base +xray-core +ucode +ucode-mod-fs +ucode-mod-uci +curl

# luci.mk does not add conffiles on its own
define Package/$(PKG_NAME)/conffiles
/etc/config/xray-app
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
