// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Lattice Semiconductor Corporation
//
// Lattice custom I2C multiplexer: a single I2C target fronts several
// downstream sensor buses. One Linux i2c_adapter is exposed per SELECT branch;
// each transaction is repacked into the multiplexer's SELECT/CTRL_ADDR frame.

#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/slab.h>

#define LSC_I2C_MUX_TARGET_ADDR	0x70
#define LSC_I2C_MUX_MAX_DATA	15
#define LSC_I2C_MUX_HEADER_LEN	4

struct lsc_i2c_mux_channel {
	struct i2c_adapter adap;
	struct lsc_i2c_mux *mux;
	u8 select;
};

struct lsc_i2c_mux {
	struct i2c_client *client;
	struct i2c_adapter *parent;
	unsigned int num_channels;
	struct lsc_i2c_mux_channel *channels;
};

// CTRL_ADDR carries the direction bit in shifted form, like a normal I2C
// address byte.
static inline u8 lsc_i2c_mux_addr_byte(u16 addr, bool read)
{
	return (addr << 1) | (read ? 1 : 0);
}

static int lsc_i2c_mux_write(struct lsc_i2c_mux_channel *channel, u16 addr,
			     const u8 *buf, int len)
{
	u8 frame[LSC_I2C_MUX_HEADER_LEN + LSC_I2C_MUX_MAX_DATA];
	int data_len = len - 2;
	struct i2c_msg msg;

	if (len < 2 || data_len > LSC_I2C_MUX_MAX_DATA)
		return -EOPNOTSUPP;

	frame[0] = (channel->select << 4) | data_len;
	frame[1] = lsc_i2c_mux_addr_byte(addr, false);
	frame[2] = buf[0];
	frame[3] = buf[1];
	memcpy(&frame[4], &buf[2], data_len);

	msg.addr = LSC_I2C_MUX_TARGET_ADDR;
	msg.flags = 0;
	msg.len = LSC_I2C_MUX_HEADER_LEN + data_len;
	msg.buf = frame;

	return i2c_transfer(channel->mux->parent, &msg, 1);
}

static int lsc_i2c_mux_read(struct lsc_i2c_mux_channel *channel, u16 addr,
			    const u8 *reg, u8 *buf, int len)
{
	u8 setup[LSC_I2C_MUX_HEADER_LEN];
	struct i2c_msg msg[2];

	if (len > LSC_I2C_MUX_MAX_DATA)
		return -EOPNOTSUPP;

	setup[0] = (channel->select << 4) | len;
	setup[1] = lsc_i2c_mux_addr_byte(addr, true);
	setup[2] = reg[0];
	setup[3] = reg[1];

	msg[0].addr = LSC_I2C_MUX_TARGET_ADDR;
	msg[0].flags = 0;
	msg[0].len = LSC_I2C_MUX_HEADER_LEN;
	msg[0].buf = setup;

	msg[1].addr = LSC_I2C_MUX_TARGET_ADDR;
	msg[1].flags = I2C_M_RD;
	msg[1].len = len;
	msg[1].buf = buf;

	return i2c_transfer(channel->mux->parent, msg, 2);
}

static int lsc_i2c_mux_xfer(struct i2c_adapter *adap, struct i2c_msg *msgs,
			    int num)
{
	struct lsc_i2c_mux_channel *channel = i2c_get_adapdata(adap);
	int ret;

	if (num == 1 && !(msgs[0].flags & I2C_M_RD))
		ret = lsc_i2c_mux_write(channel, msgs[0].addr,
					msgs[0].buf, msgs[0].len);
	else if (num == 2 && !(msgs[0].flags & I2C_M_RD) &&
		 (msgs[1].flags & I2C_M_RD) && msgs[0].len == 2 &&
		 msgs[0].addr == msgs[1].addr)
		ret = lsc_i2c_mux_read(channel, msgs[0].addr,
				       msgs[0].buf, msgs[1].buf, msgs[1].len);
	else
		return -EOPNOTSUPP;

	return ret < 0 ? ret : num;
}

static u32 lsc_i2c_mux_functionality(struct i2c_adapter *adap)
{
	return I2C_FUNC_I2C | I2C_FUNC_SMBUS_EMUL;
}

static const struct i2c_algorithm lsc_i2c_mux_algo = {
	.master_xfer = lsc_i2c_mux_xfer,
	.functionality = lsc_i2c_mux_functionality,
};

static int lsc_i2c_mux_add_channel(struct lsc_i2c_mux *mux,
				   struct lsc_i2c_mux_channel *channel,
				   struct device_node *node)
{
	u32 select;
	int ret;

	ret = of_property_read_u32(node, "reg", &select);
	if (ret || select > 0xF)
		return -EINVAL;

	channel->mux = mux;
	channel->select = select;
	channel->adap.owner = THIS_MODULE;
	channel->adap.algo = &lsc_i2c_mux_algo;
	channel->adap.dev.parent = &mux->client->dev;
	channel->adap.dev.of_node = node;
	channel->adap.retries = 3;
	i2c_set_adapdata(&channel->adap, channel);
	snprintf(channel->adap.name, sizeof(channel->adap.name),
		 "lsc-i2c-mux select %u", select);

	return i2c_add_adapter(&channel->adap);
}

static int lsc_i2c_mux_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct device_node *node;
	struct lsc_i2c_mux *mux;
	unsigned int i = 0;
	int ret;

	mux = devm_kzalloc(dev, sizeof(*mux), GFP_KERNEL);
	if (!mux)
		return -ENOMEM;

	mux->client = client;
	mux->parent = client->adapter;
	mux->num_channels = of_get_child_count(dev->of_node);
	if (!mux->num_channels)
		return dev_err_probe(dev, -EINVAL, "no channels defined\n");

	mux->channels = devm_kcalloc(dev, mux->num_channels,
				     sizeof(*mux->channels), GFP_KERNEL);
	if (!mux->channels)
		return -ENOMEM;

	i2c_set_clientdata(client, mux);

	for_each_child_of_node(dev->of_node, node) {
		ret = lsc_i2c_mux_add_channel(mux, &mux->channels[i], node);
		if (ret) {
			of_node_put(node);
			goto unwind;
		}
		i++;
	}

	return 0;

unwind:
	while (i--)
		i2c_del_adapter(&mux->channels[i].adap);
	return ret;
}

static void lsc_i2c_mux_remove(struct i2c_client *client)
{
	struct lsc_i2c_mux *mux = i2c_get_clientdata(client);
	unsigned int i = mux->num_channels;

	while (i--)
		i2c_del_adapter(&mux->channels[i].adap);
	
	dev_info(&client->dev, "lsc_i2c_mux_remove()\n");
}

static const struct of_device_id lsc_i2c_mux_of_match[] = {
	{ .compatible = "lsc,i2c-mux" },
	{ }
};
MODULE_DEVICE_TABLE(of, lsc_i2c_mux_of_match);

static struct i2c_driver lsc_i2c_mux_driver = {
	.driver = {
		.name = "lsc-i2c-mux",
		.of_match_table = lsc_i2c_mux_of_match,
	},
	.probe = lsc_i2c_mux_probe,
	.remove = lsc_i2c_mux_remove,
};
module_i2c_driver(lsc_i2c_mux_driver);

MODULE_DESCRIPTION("Lattice custom I2C multiplexer");
MODULE_LICENSE("GPL");
