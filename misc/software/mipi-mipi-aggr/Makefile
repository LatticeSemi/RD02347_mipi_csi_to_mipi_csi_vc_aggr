# SPDX-License-Identifier: GPL-2.0-only
# Copyright (C) 2026 Lattice Semiconductor Corporation
#
# Out-of-tree build for the Lattice dual-IMX258 CSI-2 virtual-channel aggregator.
# Builds three modules: lsc_i2c_mux.ko, lsc_imx258.ko and lsc_csi2_aggr.ko.

obj-m += lsc_i2c_mux/lsc_i2c_mux.o
obj-m += imx258/lsc_imx258.o
obj-m += lsc_csi2_aggr/lsc_csi2_aggr.o

KDIR ?= /lib/modules/$(shell uname -r)/build

DTC     ?= dtc
OVERLAY := overlay/lsc-csi-aggr-overlay.dts
DTBO    := lsc-csi-aggr.dtbo

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

dtbo: $(DTBO)

$(DTBO): $(OVERLAY)
	$(DTC) -@ -I dts -O dtb -o $@ $<

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
	rm -f $(DTBO)

.PHONY: all dtbo clean
