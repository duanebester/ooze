################################################################################
#
# ooze
#
################################################################################

OOZE_SITE = $(BR2_EXTERNAL_OOZE_PATH)/../app
OOZE_SITE_METHOD = local
OOZE_DEPENDENCIES = host-pkgconf fontconfig freetype gooey harfbuzz libpng

# `zig build --system` reads dependencies from here, in directories named by hash, and
# downloads nothing.
OOZE_ZIG_PACKAGES = $(@D)/zig-system
OOZE_GOOEY_HASH = $$(sed -n 's/.*\.hash = "\(gooey-[^"]*\)".*/\1/p' $(@D)/build.zig.zon)

define OOZE_BUILD_CMDS
	mkdir -p $(OOZE_ZIG_PACKAGES)
	ln -sfn $(GOOEY_DIR) $(OOZE_ZIG_PACKAGES)/$(OOZE_GOOEY_HASH)
	cd $(@D) && $(TARGET_MAKE_ENV) zig build \
		--system $(OOZE_ZIG_PACKAGES) \
		-Dtarget=aarch64-linux-gnu.2.38 \
		-Doptimize=safe \
		--search-prefix $(STAGING_DIR)/usr \
		--prefix $(@D)/out
endef

define OOZE_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/out/bin/oozed $(TARGET_DIR)/usr/bin/oozed
	$(INSTALL) -D -m 0755 $(@D)/out/bin/ooze-shell $(TARGET_DIR)/usr/bin/ooze-shell
endef

# Approved commands run as this user. Keep the id in step with oozed.zig.
define OOZE_USERS
	agent 1000 agent 1000 * /var/lib/ooze/workspace /bin/sh - Ooze commands
endef

# The conversation is private to oozed; commands own only the workspace.
define OOZE_PERMISSIONS
	/var/lib/ooze d 711 0 0 - - - - -
endef

$(eval $(generic-package))
