################################################################################
#
# gooey
#
################################################################################

# Change this together with the url and hash in app/build.zig.zon.
GOOEY_VERSION = 8ef2587163accb0b2ecdd604cdc336cd8cd464a3
GOOEY_SITE = $(call github,duanebester,gooey,$(GOOEY_VERSION))
GOOEY_LICENSE_FILES = LICENSE
GOOEY_INSTALL_TARGET = NO

$(eval $(generic-package))
