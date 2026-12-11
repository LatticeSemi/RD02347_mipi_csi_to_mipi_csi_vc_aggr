# MIPI CSI-2 to MIPI CSI-2 Virtual Channel Aggregation Reference Design

## Introduction
The CertusPro™-NX Mobile Industry Processor Interface (MIPI®) Camera Serial Interface-2 (CSI-2) to MIPI CSI-2 Virtual Channel (VC) Aggregation reference design demonstrates the functionality of transferring aggregated MIPI CSI-2 sensor video data streams to a single MIPI CSI-2 interface. Built on the CertusPro™-NX Vision Board, this design includes Raspberry Pi driver support. This reference design showcases the complete data path: capturing data from multiple camera sensors, aggregate data paths into one stream, transferring the stream to Raspberry Pi 5 through MIPI CSI-2 over D-PHY interface, and rendering the video on the Raspberry Pi 5 screen through the provided software driver.


## Features

Key features of the MIPI CSI-2 to MIPI CSI-2 VC Aggregation reference design include:
- The Lattice MIPI CSI/DSI IP in this reference design is configured as a D-PHY receiver (RX) to interface with the IMX258 cameras. Each instance of the MIPI RX IP supports two D-PHY lanes or four D-PHY lanes up to 1000 Mbps, with the default configuration being four D-PHY lanes at 750 Mbps. The IP receives, processes, and converts incoming MIPI CSI-2 video payload packets up to 1080p into MIPI Byte Streaming Interface (MBSI) packets.
- The Lattice MIPI CSI/DSI IP is also configured as a D-PHY transmitter (TX) to interface with Raspberry Pi 5. This instance of the MIPI TX IP supports two or four D-PHY lanes up to 1500 Mbps, with the default configuration being four D-PHY lanes at 1500 Mbps. The IP performs substitution of the VC field and recalculates the ECC value in the CSI-2 packet header. Then, the aggregated MBSI packets are processed into MIPI D-PHY payloads and transmitted to Raspberry Pi 5.
- The MIPI Byte Streaming Interface (MBSI) Aggregator, a custom IP provided with this reference design, merges the MBSI outputs of two MIPI CSI-2 receivers into a single MBSI stream. Each receiver channel has its own dual-clock line buffer that performs store-and-forward of complete packets. A round-robin arbiter forwards each buffered packet to the MIPI TX IP and tags it with the virtual channel of its source.
- An I2C control path lets Raspberry Pi 5 configure both IMX258 sensors through a single I2C target address (0x70). The path consists of the Lattice I2C Target IP, which faces the host, two Lattice I2C Controller IP instances, one for each camera, and the I2C Multiplexer, a custom IP provided with this reference design. The I2C Multiplexer forwards each host command to the I2C Controller IP selected by the SELECT field of the command.
- Raspberry Pi 5 software support is provided as source code: three Linux kernel modules (lsc_i2c_mux for the I2C Multiplexer, lsc_imx258 for the IMX258 sensor, and lsc_csi2_aggr for the virtual channel aggregator), the lsc-csi-aggr device tree overlay with dtparam options for lane count and link frequency, and shell scripts that configure the media pipeline and display both virtual channels.

## Getting started

Refer to the Reference Design User Guide in the [docs](docs) folder for more information.

### Software Setup on Raspberry Pi 5

The software is located in [misc/software/mipi-mipi-aggr](misc/software/mipi-mipi-aggr).

1. Install the build and runtime tools: `build-essential`, `linux-headers-$(uname -r)`, `device-tree-compiler`, `v4l-utils` and the GStreamer packages.
2. Build the kernel modules (`lsc_i2c_mux.ko`, `lsc_imx258.ko` and `lsc_csi2_aggr.ko`) with `make`, and the device tree overlay with `make dtbo`.
3. Copy `lsc-csi-aggr.dtbo` to the firmware overlays folder, set `camera_auto_detect=0`, and add `dtoverlay=lsc-csi-aggr` to `config.txt`, followed by the `dtparam` lane and link frequency settings that match the programmed FPGA bitstream. Reboot.
4. Run [configure_pipeline_stream.sh](misc/software/mipi-mipi-aggr/configure_pipeline_stream.sh) to load the modules, configure the media pipeline and display both virtual channels live. The camera width, height and frame rate can be passed as optional arguments.
5. Optionally, run [configure_pipeline_measure_fps.sh](misc/software/mipi-mipi-aggr/configure_pipeline_measure_fps.sh) to stream without a display and report the measured frame rate per virtual channel.

## Project and Executables
| Directory                                                                                                                      | Description                                                                  |
|:-------------------------------------------------------------------------------------------------------------------------------|:-----------------------------------------------------------------------------|
| [mipi_csi_to_mipi_csi_vc_aggr.rdf](fpga_lfcpnx/radiant/mipi_csi_to_mipi_csi_vc_aggr.rdf)                                       | Lattice Radiant project file for reference design                            |
| [mipi_csi_to_mipi_csi_vc_aggr.sbx](fpga_lfcpnx/radiant/propelbld_mipi_csi_to_mipi_csi_vc_aggr/mipi_csi_to_mipi_csi_vc_aggr.sbx) | Lattice Propel Builder project file for reference design                     |
| [mipi_csi_to_mipi_csi_vc_aggr_impl_1.bit](fpga_lfcpnx/precompiled_file/mipi_csi_to_mipi_csi_vc_aggr_impl_1.bit)                | Precompiled bit file (IP Evaluation) to run reference design on the hardware |


## File Directory
```
<RD02347_mipi_csi_to_mipi_csi_vc_aggr>
├── docs                                            (Documentation and Reference Design User Guide)
├── fpga_lfcpnx                                     (Project files used in this design for device CPNX)
│   ├── precompiled_file                            (Precompiled bitstream for this design)
│   └── radiant                                     (Radiant and Propel Builder project materials for this design)
│       ├── propelbld_mipi_csi_to_mipi_csi_vc_aggr  (Propel Builder project materials for this design)
│       ├── src
│       │   └── constraints
│       └── verification
└── misc                                            (Non-FPGA related files)
    ├── custom_ip                                   (Lattice IP Packagers for custom IPs: I2C multiplexer and MIPI aggregator)
    └── software                                    (Software Application and Driver)
        └── mipi-mipi-aggr                          (Build files and pipeline scripts)
            ├── imx258                              (IMX258 sensor driver)
            ├── lsc_csi2_aggr                       (FPGA MIPI CSI-2 virtual channel aggregator driver)
            ├── lsc_i2c_mux                         (Lattice custom I2C multiplexer driver)
            └── overlay                             (Device tree overlay)
```

## Linux Environment
| Item         | Version                                              |
|--------------|------------------------------------------------------|
| Platform     | Raspberry Pi 5                                       |
| OS           | Raspberry Pi OS (64-bit), Debian version 13 - Trixie |
| Kernel       | 6.12 or later                                        |

## Known Issues
1. The IMX258 camera sensor transmits two consecutive long packets with short horizontal blanking (HBLANK) in between, with an extended HBLANK duration every two lines resulting in uneven line duration. Due to this behavior, the MIPI Byte Streaming Interface (MBSI) Aggregator may experience FIFO overflow even when the Line Buffer Depth is sufficient to store one line, as data from the subsequent line may enter the FIFO before the previous line is processed. It is recommended to increase the Line Buffer Depth to accommodate up to two lines if FIFO overflow is observed.


## Resources
[Lattice Semiconductor Support Center](https://www.latticesemi.com/support)
