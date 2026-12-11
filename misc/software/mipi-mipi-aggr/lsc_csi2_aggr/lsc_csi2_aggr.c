// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Lattice Semiconductor Corporation
//
// Lattice MIPI CSI-2 virtual-channel aggregator (FPGA MIPI Byte Streaming
// Aggregator): two CSI-2 sensors in, one CSI-2 link out, every packet of an
// input re-tagged with that input's virtual channel. The FPGA has no runtime
// control interface, so this subdev only describes the output link to the
// CSI-2 receiver and starts/stops the sensors behind it. The VC of each input
// is fixed by the bitstream and is described in device tree.
//
// The pad layout targets the Raspberry Pi rp1-cfe receiver. It binds a single
// source subdev, links that subdev's source pads in index order to its CSI-2
// channels 0..3, and reads one VC per channel from get_frame_desc. Channel 1
// is a metadata-only node, so it gets an unused pad:
//   pad 0, 1: sinks from the sensors on aggregator inputs 0 and 1
//   pad 2:    source carrying input 0 -> rp1-cfe channel 0 (csi2_ch0)
//   pad 3:    unused source           -> rp1-cfe channel 1 (embedded)
//   pad 4:    source carrying input 1 -> rp1-cfe channel 2 (csi2_ch2)

#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/property.h>
#include <linux/version.h>
#include <media/mipi-csi2.h>
#include <media/v4l2-async.h>
#include <media/v4l2-ctrls.h>
#include <media/v4l2-fwnode.h>
#include <media/v4l2-subdev.h>

#define LSC_AGGR_NAME		"lsc-csi2-aggr"
#define LSC_AGGR_NUM_INPUTS	2
/* Device-tree port of the output link; ports 0 and 1 are the inputs. */
#define LSC_AGGR_OUTPUT_PORT	2

/* rp1-cfe programs the VC into a 2-bit field (csi2.c: VC_MASK GENMASK(6, 5)). */
#define LSC_AGGR_MAX_VC		3

#define LSC_AGGR_DEFAULT_WIDTH	1920
#define LSC_AGGR_DEFAULT_HEIGHT	1080
#define LSC_AGGR_DEFAULT_CODE	MEDIA_BUS_FMT_SRGGB10_1X10

enum lsc_aggr_pad {
	LSC_AGGR_PAD_SINK0,
	LSC_AGGR_PAD_SINK1,
	LSC_AGGR_PAD_SOURCE0,
	LSC_AGGR_PAD_UNUSED,
	LSC_AGGR_PAD_SOURCE1,
	LSC_AGGR_NUM_PADS,
};

static const unsigned int lsc_aggr_source_pad[LSC_AGGR_NUM_INPUTS] = {
	LSC_AGGR_PAD_SOURCE0,
	LSC_AGGR_PAD_SOURCE1,
};

struct lsc_aggr_format {
	u32 code;
	u8 data_type;
};

static const struct lsc_aggr_format lsc_aggr_formats[] = {
	{ MEDIA_BUS_FMT_SBGGR8_1X8, MIPI_CSI2_DT_RAW8 },
	{ MEDIA_BUS_FMT_SGBRG8_1X8, MIPI_CSI2_DT_RAW8 },
	{ MEDIA_BUS_FMT_SGRBG8_1X8, MIPI_CSI2_DT_RAW8 },
	{ MEDIA_BUS_FMT_SRGGB8_1X8, MIPI_CSI2_DT_RAW8 },
	{ MEDIA_BUS_FMT_SBGGR10_1X10, MIPI_CSI2_DT_RAW10 },
	{ MEDIA_BUS_FMT_SGBRG10_1X10, MIPI_CSI2_DT_RAW10 },
	{ MEDIA_BUS_FMT_SGRBG10_1X10, MIPI_CSI2_DT_RAW10 },
	{ MEDIA_BUS_FMT_SRGGB10_1X10, MIPI_CSI2_DT_RAW10 },
	{ MEDIA_BUS_FMT_SBGGR12_1X12, MIPI_CSI2_DT_RAW12 },
	{ MEDIA_BUS_FMT_SGBRG12_1X12, MIPI_CSI2_DT_RAW12 },
	{ MEDIA_BUS_FMT_SGRBG12_1X12, MIPI_CSI2_DT_RAW12 },
	{ MEDIA_BUS_FMT_SRGGB12_1X12, MIPI_CSI2_DT_RAW12 },
};

struct lsc_aggr_input {
	struct v4l2_subdev *sensor;
	bool streaming;
	u32 vc;
};

struct lsc_aggr {
	struct device *dev;
	struct v4l2_subdev sd;
	struct media_pad pads[LSC_AGGR_NUM_PADS];
	struct v4l2_ctrl_handler ctrl_handler;
	struct v4l2_async_notifier notifier;
	struct lsc_aggr_input inputs[LSC_AGGR_NUM_INPUTS];
	/* Menu storage for V4L2_CID_LINK_FREQ; must outlive the control. */
	s64 link_freq;
};

struct lsc_aggr_connection {
	struct v4l2_async_connection base;
	unsigned int input;
};

static inline struct lsc_aggr *to_lsc_aggr(struct v4l2_subdev *sd)
{
	return container_of(sd, struct lsc_aggr, sd);
}

static const struct lsc_aggr_format *lsc_aggr_find_format(u32 code)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(lsc_aggr_formats); i++)
		if (lsc_aggr_formats[i].code == code)
			return &lsc_aggr_formats[i];

	return NULL;
}

static bool lsc_aggr_is_sink(unsigned int pad)
{
	return pad == LSC_AGGR_PAD_SINK0 || pad == LSC_AGGR_PAD_SINK1;
}

/* Returns the input carried by a source pad, or -EINVAL for any other pad. */
static int lsc_aggr_source_pad_to_input(unsigned int pad)
{
	unsigned int i;

	for (i = 0; i < LSC_AGGR_NUM_INPUTS; i++)
		if (lsc_aggr_source_pad[i] == pad)
			return i;

	return -EINVAL;
}

static int lsc_aggr_init_state(struct v4l2_subdev *sd,
			       struct v4l2_subdev_state *state)
{
	unsigned int pad;

	for (pad = 0; pad < LSC_AGGR_NUM_PADS; pad++) {
		struct v4l2_mbus_framefmt *fmt =
			v4l2_subdev_state_get_format(state, pad);

		fmt->width = LSC_AGGR_DEFAULT_WIDTH;
		fmt->height = LSC_AGGR_DEFAULT_HEIGHT;
		fmt->code = LSC_AGGR_DEFAULT_CODE;
		fmt->field = V4L2_FIELD_NONE;
		fmt->colorspace = V4L2_COLORSPACE_RAW;
	}

	return 0;
}

static int lsc_aggr_enum_mbus_code(struct v4l2_subdev *sd,
				   struct v4l2_subdev_state *state,
				   struct v4l2_subdev_mbus_code_enum *code)
{
	if (lsc_aggr_is_sink(code->pad)) {
		if (code->index >= ARRAY_SIZE(lsc_aggr_formats))
			return -EINVAL;

		code->code = lsc_aggr_formats[code->index].code;
		return 0;
	}

	/* A source pad carries its sink's format unchanged. */
	if (lsc_aggr_source_pad_to_input(code->pad) < 0 || code->index > 0)
		return -EINVAL;

	code->code = v4l2_subdev_state_get_format(state, code->pad)->code;
	return 0;
}

/*
 * The unused pad reports no format. rp1-cfe links it to its channel 1 sink,
 * and v4l2_subdev_link_validate() skips a link whose source format cannot be
 * read, so that link never blocks streaming on channels 0 and 2.
 */
static int lsc_aggr_get_fmt(struct v4l2_subdev *sd,
			    struct v4l2_subdev_state *state,
			    struct v4l2_subdev_format *format)
{
	if (format->pad == LSC_AGGR_PAD_UNUSED)
		return -EINVAL;

	return v4l2_subdev_get_fmt(sd, state, format);
}

static int lsc_aggr_set_fmt(struct v4l2_subdev *sd,
			    struct v4l2_subdev_state *state,
			    struct v4l2_subdev_format *format)
{
	unsigned int input;

	/* Source pads mirror their sink; the unused pad has no format. */
	if (!lsc_aggr_is_sink(format->pad))
		return lsc_aggr_get_fmt(sd, state, format);

	if (!lsc_aggr_find_format(format->format.code))
		format->format.code = LSC_AGGR_DEFAULT_CODE;
	format->format.field = V4L2_FIELD_NONE;

	input = format->pad;
	*v4l2_subdev_state_get_format(state, format->pad) = format->format;
	*v4l2_subdev_state_get_format(state, lsc_aggr_source_pad[input]) =
		format->format;

	return 0;
}

static int lsc_aggr_get_frame_desc(struct v4l2_subdev *sd, unsigned int pad,
				   struct v4l2_mbus_frame_desc *fd)
{
	struct lsc_aggr *aggr = to_lsc_aggr(sd);
	const struct lsc_aggr_format *format;
	struct v4l2_subdev_state *state;
	int input;
	u32 code;

	input = lsc_aggr_source_pad_to_input(pad);
	if (input < 0)
		return -EINVAL;

	state = v4l2_subdev_lock_and_get_active_state(sd);
	code = v4l2_subdev_state_get_format(state, pad)->code;
	v4l2_subdev_unlock_state(state);

	format = lsc_aggr_find_format(code);
	if (!format)
		return -EINVAL;

	memset(fd, 0, sizeof(*fd));
	fd->type = V4L2_MBUS_FRAME_DESC_TYPE_CSI2;
	fd->num_entries = 1;
	fd->entry[0].stream = 0;
	fd->entry[0].pixelcode = code;
	fd->entry[0].bus.csi2.vc = aggr->inputs[input].vc;
	fd->entry[0].bus.csi2.dt = format->data_type;

	return 0;
}

static void lsc_aggr_stop_inputs(struct lsc_aggr *aggr)
{
	unsigned int i;

	for (i = 0; i < LSC_AGGR_NUM_INPUTS; i++) {
		struct lsc_aggr_input *in = &aggr->inputs[i];

		if (!in->streaming)
			continue;

		v4l2_subdev_call(in->sensor, video, s_stream, 0);
		in->streaming = false;
	}
}

/*
 * rp1-cfe calls this once, after every enabled capture node is streaming, so
 * both sensors start together. A sensor whose VC has no enabled capture node
 * still streams; the receiver simply does not capture that VC.
 */
static int lsc_aggr_s_stream(struct v4l2_subdev *sd, int enable)
{
	struct lsc_aggr *aggr = to_lsc_aggr(sd);
	unsigned int i;
	int ret;

	if (!enable) {
		lsc_aggr_stop_inputs(aggr);
		return 0;
	}

	for (i = 0; i < LSC_AGGR_NUM_INPUTS; i++) {
		struct lsc_aggr_input *in = &aggr->inputs[i];

		ret = v4l2_subdev_call(in->sensor, video, s_stream, 1);
		if (ret) {
			dev_err(aggr->dev, "input %u: failed to start sensor: %d\n",
				i, ret);
			lsc_aggr_stop_inputs(aggr);
			return ret;
		}
		in->streaming = true;
	}

	return 0;
}

static const struct v4l2_subdev_video_ops lsc_aggr_video_ops = {
	.s_stream = lsc_aggr_s_stream,
};

static const struct v4l2_subdev_pad_ops lsc_aggr_pad_ops = {
	.enum_mbus_code = lsc_aggr_enum_mbus_code,
	.get_fmt = lsc_aggr_get_fmt,
	.set_fmt = lsc_aggr_set_fmt,
	.get_frame_desc = lsc_aggr_get_frame_desc,
};

static const struct v4l2_subdev_ops lsc_aggr_subdev_ops = {
	.video = &lsc_aggr_video_ops,
	.pad = &lsc_aggr_pad_ops,
};

static const struct v4l2_subdev_internal_ops lsc_aggr_internal_ops = {
	.init_state = lsc_aggr_init_state,
};

static const struct media_entity_operations lsc_aggr_entity_ops = {
	.link_validate = v4l2_subdev_link_validate,
};

static int lsc_aggr_notify_bound(struct v4l2_async_notifier *notifier,
				 struct v4l2_subdev *subdev,
				 struct v4l2_async_connection *asc)
{
	struct lsc_aggr *aggr = container_of(notifier, struct lsc_aggr, notifier);
	struct lsc_aggr_connection *conn =
		container_of(asc, struct lsc_aggr_connection, base);
	unsigned int source_pad;
	int ret;

	for (source_pad = 0; source_pad < subdev->entity.num_pads; source_pad++)
		if (subdev->entity.pads[source_pad].flags & MEDIA_PAD_FL_SOURCE)
			break;

	if (source_pad == subdev->entity.num_pads) {
		dev_err(aggr->dev, "input %u: %s has no source pad\n",
			conn->input, subdev->name);
		return -EINVAL;
	}

	ret = media_create_pad_link(&subdev->entity, source_pad,
				    &aggr->sd.entity, conn->input,
				    MEDIA_LNK_FL_ENABLED | MEDIA_LNK_FL_IMMUTABLE);
	if (ret)
		return ret;

	aggr->inputs[conn->input].sensor = subdev;
	dev_info(aggr->dev, "input %u: %s, VC %u\n", conn->input, subdev->name,
		 aggr->inputs[conn->input].vc);

	return 0;
}

static void lsc_aggr_notify_unbind(struct v4l2_async_notifier *notifier,
				   struct v4l2_subdev *subdev,
				   struct v4l2_async_connection *asc)
{
	struct lsc_aggr *aggr = container_of(notifier, struct lsc_aggr, notifier);
	struct lsc_aggr_connection *conn =
		container_of(asc, struct lsc_aggr_connection, base);

	aggr->inputs[conn->input].sensor = NULL;
	aggr->inputs[conn->input].streaming = false;
}

static const struct v4l2_async_notifier_operations lsc_aggr_notify_ops = {
	.bound = lsc_aggr_notify_bound,
	.unbind = lsc_aggr_notify_unbind,
};

/*
 * The VCs must match the bitstream, fit the receiver's 2-bit VC field and
 * differ from each other. The property is required so that a missing entry
 * cannot silently fall back to a VC the FPGA does not send.
 */
static int lsc_aggr_parse_virtual_channels(struct lsc_aggr *aggr)
{
	struct device *dev = aggr->dev;
	unsigned int i, j;
	int ret;

	for (i = 0; i < LSC_AGGR_NUM_INPUTS; i++) {
		struct fwnode_handle *ep;
		u32 vc;

		ep = fwnode_graph_get_endpoint_by_id(dev_fwnode(dev), i, 0, 0);
		if (!ep)
			return dev_err_probe(dev, -ENODEV,
					     "input %u: no endpoint\n", i);

		ret = fwnode_property_read_u32(ep, "lsc,virtual-channel", &vc);
		fwnode_handle_put(ep);
		if (ret)
			return dev_err_probe(dev, ret,
					     "input %u: missing lsc,virtual-channel\n", i);

		if (vc > LSC_AGGR_MAX_VC)
			return dev_err_probe(dev, -EINVAL,
					     "input %u: VC %u above %u\n",
					     i, vc, LSC_AGGR_MAX_VC);

		for (j = 0; j < i; j++)
			if (aggr->inputs[j].vc == vc)
				return dev_err_probe(dev, -EINVAL,
						     "inputs %u and %u both use VC %u\n",
						     j, i, vc);

		aggr->inputs[i].vc = vc;
	}

	return 0;
}

static int lsc_aggr_parse_output(struct lsc_aggr *aggr)
{
	struct v4l2_fwnode_endpoint bus_cfg = {
		.bus_type = V4L2_MBUS_CSI2_DPHY,
	};
	struct device *dev = aggr->dev;
	struct fwnode_handle *ep;
	int ret;

	ep = fwnode_graph_get_endpoint_by_id(dev_fwnode(dev),
					     LSC_AGGR_OUTPUT_PORT, 0, 0);
	if (!ep)
		return dev_err_probe(dev, -ENODEV, "output: no endpoint\n");

	ret = v4l2_fwnode_endpoint_alloc_parse(ep, &bus_cfg);
	fwnode_handle_put(ep);
	if (ret)
		return dev_err_probe(dev, ret, "output: failed to parse endpoint\n");

	if (bus_cfg.nr_of_link_frequencies != 1 || !bus_cfg.link_frequencies[0]) {
		ret = dev_err_probe(dev, -EINVAL,
				    "output: needs exactly one non-zero link-frequencies entry\n");
		goto out;
	}

	aggr->link_freq = bus_cfg.link_frequencies[0];

out:
	v4l2_fwnode_endpoint_free(&bus_cfg);
	return ret;
}

/*
 * rp1-cfe derives its D-PHY rate from the first subdev upstream of its CSI-2
 * receiver that exposes V4L2_CID_LINK_FREQ. Without this control it would
 * reach the sensors and use their (input-side) link frequency instead.
 */
static int lsc_aggr_init_controls(struct lsc_aggr *aggr)
{
	struct v4l2_ctrl *ctrl;
	int ret;

	ret = v4l2_ctrl_handler_init(&aggr->ctrl_handler, 1);
	if (ret)
		return ret;

	ctrl = v4l2_ctrl_new_int_menu(&aggr->ctrl_handler, NULL,
				      V4L2_CID_LINK_FREQ, 0, 0, &aggr->link_freq);
	if (ctrl)
		ctrl->flags |= V4L2_CTRL_FLAG_READ_ONLY;

	ret = aggr->ctrl_handler.error;
	if (ret) {
		v4l2_ctrl_handler_free(&aggr->ctrl_handler);
		return dev_err_probe(aggr->dev, ret, "control init failed\n");
	}

	aggr->sd.ctrl_handler = &aggr->ctrl_handler;
	return 0;
}

static int lsc_aggr_register_notifier(struct lsc_aggr *aggr)
{
	struct device *dev = aggr->dev;
	unsigned int i;
	int ret;

	v4l2_async_subdev_nf_init(&aggr->notifier, &aggr->sd);
	aggr->notifier.ops = &lsc_aggr_notify_ops;

	for (i = 0; i < LSC_AGGR_NUM_INPUTS; i++) {
		struct lsc_aggr_connection *conn;
		struct fwnode_handle *ep;

		ep = fwnode_graph_get_endpoint_by_id(dev_fwnode(dev), i, 0, 0);
		if (!ep) {
			ret = dev_err_probe(dev, -ENODEV, "input %u: no endpoint\n", i);
			goto err_cleanup;
		}

		conn = v4l2_async_nf_add_fwnode_remote(&aggr->notifier, ep,
						       struct lsc_aggr_connection);
		fwnode_handle_put(ep);
		if (IS_ERR(conn)) {
			ret = dev_err_probe(dev, PTR_ERR(conn),
					    "input %u: failed to add sensor\n", i);
			goto err_cleanup;
		}
		conn->input = i;
	}

	ret = v4l2_async_nf_register(&aggr->notifier);
	if (ret) {
		dev_err_probe(dev, ret, "failed to register notifier\n");
		goto err_cleanup;
	}

	return 0;

err_cleanup:
	v4l2_async_nf_cleanup(&aggr->notifier);
	return ret;
}

static void lsc_aggr_unregister_notifier(struct lsc_aggr *aggr)
{
	v4l2_async_nf_unregister(&aggr->notifier);
	v4l2_async_nf_cleanup(&aggr->notifier);
}

static int lsc_aggr_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct lsc_aggr *aggr;
	unsigned int i;
	int ret;

	aggr = devm_kzalloc(dev, sizeof(*aggr), GFP_KERNEL);
	if (!aggr)
		return -ENOMEM;

	aggr->dev = dev;
	platform_set_drvdata(pdev, aggr);

	ret = lsc_aggr_parse_virtual_channels(aggr);
	if (ret)
		return ret;

	ret = lsc_aggr_parse_output(aggr);
	if (ret)
		return ret;

	v4l2_subdev_init(&aggr->sd, &lsc_aggr_subdev_ops);
	aggr->sd.internal_ops = &lsc_aggr_internal_ops;
	aggr->sd.owner = THIS_MODULE;
	aggr->sd.dev = dev;
	aggr->sd.fwnode = dev_fwnode(dev);
	aggr->sd.flags |= V4L2_SUBDEV_FL_HAS_DEVNODE;
	strscpy(aggr->sd.name, LSC_AGGR_NAME, sizeof(aggr->sd.name));
	v4l2_set_subdevdata(&aggr->sd, aggr);

	ret = lsc_aggr_init_controls(aggr);
	if (ret)
		return ret;

	for (i = 0; i < LSC_AGGR_NUM_PADS; i++)
		aggr->pads[i].flags = lsc_aggr_is_sink(i) ?
				      MEDIA_PAD_FL_SINK : MEDIA_PAD_FL_SOURCE;

	aggr->sd.entity.function = MEDIA_ENT_F_VID_IF_BRIDGE;
	aggr->sd.entity.ops = &lsc_aggr_entity_ops;

	ret = media_entity_pads_init(&aggr->sd.entity, LSC_AGGR_NUM_PADS,
				     aggr->pads);
	if (ret)
		goto err_free_controls;

	ret = v4l2_subdev_init_finalize(&aggr->sd);
	if (ret)
		goto err_entity_cleanup;

	ret = lsc_aggr_register_notifier(aggr);
	if (ret)
		goto err_subdev_cleanup;

	ret = v4l2_async_register_subdev(&aggr->sd);
	if (ret) {
		dev_err_probe(dev, ret, "failed to register subdev\n");
		goto err_unregister_notifier;
	}

	dev_info(dev, "VC %u (input 0), VC %u (input 1), output link frequency %lld\n",
		 aggr->inputs[0].vc, aggr->inputs[1].vc, aggr->link_freq);

	return 0;

err_unregister_notifier:
	lsc_aggr_unregister_notifier(aggr);
err_subdev_cleanup:
	v4l2_subdev_cleanup(&aggr->sd);
err_entity_cleanup:
	media_entity_cleanup(&aggr->sd.entity);
err_free_controls:
	v4l2_ctrl_handler_free(&aggr->ctrl_handler);
	return ret;
}

static void lsc_aggr_remove(struct platform_device *pdev)
{
	struct lsc_aggr *aggr = platform_get_drvdata(pdev);

	v4l2_async_unregister_subdev(&aggr->sd);
	lsc_aggr_unregister_notifier(aggr);
	v4l2_subdev_cleanup(&aggr->sd);
	media_entity_cleanup(&aggr->sd.entity);
	v4l2_ctrl_handler_free(&aggr->ctrl_handler);
}

static const struct of_device_id lsc_aggr_of_match[] = {
	{ .compatible = "lsc,csi2-aggr" },
	{ /* sentinel */ }
};
MODULE_DEVICE_TABLE(of, lsc_aggr_of_match);

static struct platform_driver lsc_aggr_driver = {
	.driver = {
		.name = LSC_AGGR_NAME,
		.of_match_table = lsc_aggr_of_match,
	},
	.probe = lsc_aggr_probe,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 11, 0)
	.remove = lsc_aggr_remove,
#else
	.remove_new = lsc_aggr_remove,
#endif
};
module_platform_driver(lsc_aggr_driver);

MODULE_DESCRIPTION("Lattice MIPI CSI-2 virtual-channel aggregator bridge");
MODULE_LICENSE("GPL");
