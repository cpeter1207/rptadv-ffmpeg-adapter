/**
 * @file descriptor_smoke.c
 * @brief Verify that a C consumer can run an ABI-v1 FFmpeg graph.
 */

#include <assert.h>
#include <math.h>
#include <string.h>

#include "rptadv_ffmpeg_adapter/rptadv_ffmpeg_adapter.h"

_Static_assert(RPTADV_FFMPEG_ADAPTER_DESCRIPTOR_V1_MIN_SIZE <
	       RPTADV_FFMPEG_ADAPTER_DESCRIPTOR_V1_PROCESS_BLOCK_MIN_SIZE,
	       "process_block must remain appended after the original ABI-v1 prefix");

/** @brief Return whether two single-precision values are sufficiently equal. */
static int approximately_equal(float left, float right)
{
	return fabsf(left - right) < 0.0001F;
}

/** @brief Exact-block users can optionally inspect buffering without consuming PCM. */
static void test_buffering_capability(const struct rptadv_ffmpeg_adapter_descriptor *descriptor)
{
	assert(descriptor->struct_size >=
	       RPTADV_FFMPEG_ADAPTER_DESCRIPTOR_V1_BUFFERING_MIN_SIZE);
	assert(descriptor->buffering_state != NULL);
	const struct rptadv_ffmpeg_graph_config config = {
		.struct_size = sizeof(config),
		.abi_version = 1,
		.sample_rate_hz = 48000,
		.maximum_frame_count = 8,
		.filter_description = "asetnsamples=n=16:p=0",
	};
	struct rptadv_ffmpeg_graph *graph = NULL;
	struct {
		struct rptadv_ffmpeg_buffering_state_v1 state;
		uint64_t tail;
	} result = { .state = { .struct_size = sizeof(result), .abi_version = 1 },
		     .tail = UINT64_C(0xfedcba9876543210) };
	const float input[8] = { .1F, .2F, .3F, .4F, .5F, .6F, .7F, .8F };
	float output[8];
	assert(sizeof(result.state) == 48);
	assert(descriptor->create(&config, &graph) == 0);
	for (unsigned int block = 0; block < 4; ++block) {
		if (block != 0)
			assert(descriptor->process_block(graph, input, 8, output) == 0);
		assert(descriptor->buffering_state(graph, &result.state) == 0);
		assert(result.state.flags & RPTADV_FFMPEG_BUFFERING_COUNTS_VALID);
		assert(result.state.flags & RPTADV_FFMPEG_BUFFERING_MODEL_V1);
		assert(!!(result.state.flags & RPTADV_FFMPEG_BUFFERING_LAST_BLOCK_VALID) ==
		       (block != 0));
		assert(result.state.accepted_frames == block * 8);
		assert(result.state.delivered_frames == (block == 0 ? 0 : (block - 1) * 8));
		assert(result.state.output_fifo_frames == (block == 2 ? 8 : 0));
		assert(result.state.zero_prefix_frames == (block == 1 ? 8 : 0));
		assert(result.state.zero_suffix_frames == 0);
		assert(result.tail == UINT64_C(0xfedcba9876543210));
		struct rptadv_ffmpeg_buffering_state_v1 repeated = result.state;
		assert(descriptor->buffering_state(graph, &repeated) == 0);
		assert(memcmp(&repeated, &result.state, sizeof(repeated)) == 0);
	}
	assert(descriptor->buffering_state(NULL, &result.state) == -1);
	assert(descriptor->buffering_state(graph, NULL) == -1);
	_Alignas(struct rptadv_ffmpeg_buffering_state_v1) unsigned char unaligned[49];
	memset(unaligned, 0x5a, sizeof(unaligned));
	assert(descriptor->buffering_state(
		       graph, (struct rptadv_ffmpeg_buffering_state_v1 *)(void *)(unaligned + 1)) ==
	       -1);
	for (unsigned int index = 0; index < sizeof(unaligned); ++index)
		assert(unaligned[index] == 0x5a);
	for (unsigned int invalid = 0; invalid < 3; ++invalid) {
		struct rptadv_ffmpeg_buffering_state_v1 value = result.state;
		if (invalid == 0)
			value.struct_size = 47;
		else if (invalid == 1)
			value.abi_version = 2;
		else
			value.reserved = 1;
		struct rptadv_ffmpeg_buffering_state_v1 before = value;
		assert(descriptor->buffering_state(graph, &value) == -1);
		assert(memcmp(&value, &before, sizeof(value)) == 0);
	}
	descriptor->destroy(graph);
	struct rptadv_ffmpeg_graph_config dropping = config;
	dropping.filter_description = "aselect=not(n)";
	assert(descriptor->create(&dropping, &graph) == 0);
	assert(descriptor->process_block(graph, input, 8, output) == 0);
	assert(descriptor->process_block(graph, input, 8, output) == 0);
	assert(descriptor->buffering_state(graph, &result.state) == 0);
	assert(result.state.accepted_frames == 16);
	assert(result.state.delivered_frames == 8);
	assert(result.state.zero_prefix_frames == 0);
	assert(result.state.zero_suffix_frames == 8);
	for (unsigned int index = 0; index < 8; ++index)
		assert(output[index] == 0.0F);
	descriptor->destroy(graph);
	assert(descriptor->create(&config, &graph) == 0);
	uint32_t used, generated;
	assert(descriptor->process(graph, input, 8, output, 8, &used, &generated) == 0);
	struct rptadv_ffmpeg_buffering_state_v1 before = result.state;
	assert(descriptor->buffering_state(graph, &result.state) == -3);
	assert(memcmp(&before, &result.state, sizeof(before)) == 0);
	descriptor->destroy(graph);
}

/** @brief Verify exact-block playout preserves samples buffered by FFmpeg. */
static void test_process_block_fifo(const struct rptadv_ffmpeg_adapter_descriptor *descriptor)
{
	const struct rptadv_ffmpeg_graph_config config = {
		.struct_size = sizeof(config),
		.abi_version = RPTADV_FFMPEG_ADAPTER_ABI_VERSION,
		.sample_rate_hz = 48000,
		.maximum_frame_count = 8,
		/* The filter emits only complete 16-sample frames. */
		.filter_description = "asetnsamples=n=16:p=0",
	};
	const float first[8] = { 0.10F, 0.20F, 0.30F, 0.40F,
				   0.50F, 0.60F, 0.70F, 0.80F };
	const float second[8] = { -0.10F, -0.20F, -0.30F, -0.40F,
				    -0.50F, -0.60F, -0.70F, -0.80F };
	const float third[8] = { 0.15F, 0.25F, 0.35F, 0.45F,
				   0.55F, 0.65F, 0.75F, 0.85F };
	float output[8] = { 0.0F };
	struct rptadv_ffmpeg_graph *graph = NULL;

	assert(descriptor->create(&config, &graph) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(descriptor->process_block(graph, first, 8, output) ==
	       RPTADV_FFMPEG_ADAPTER_OK);
	for (unsigned int index = 0; index < 8; ++index)
		assert(approximately_equal(output[index], 0.0F));
	assert(descriptor->process_block(graph, second, 8, output) ==
	       RPTADV_FFMPEG_ADAPTER_OK);
	for (unsigned int index = 0; index < 8; ++index)
		assert(approximately_equal(output[index], first[index]));
	assert(descriptor->process_block(graph, third, 8, output) ==
	       RPTADV_FFMPEG_ADAPTER_OK);
	for (unsigned int index = 0; index < 8; ++index)
		assert(approximately_equal(output[index], second[index]));
	descriptor->destroy(graph);
}

/**
 * @brief Audit partial-packet assembly and non-EOF draining in the real filter.
 *
 * Enabling tail padding must not turn a zero-input drain into an implicit EOF
 * or emit zeros into the middle of a finite sample-preserving graph.
 */
static void test_partial_frames_and_drain(
	const struct rptadv_ffmpeg_adapter_descriptor *descriptor)
{
	const char *filters[] = { "asetnsamples=n=16:p=0", "asetnsamples=n=16:p=1" };
	const float input[16] = { 0.125F, -0.25F, 0.375F, -0.5F, 0.625F, -0.75F, 0.875F, -1.0F,
				 0.125F, 0.25F, -0.375F, 0.5F, -0.625F, 0.75F, -0.875F, 1.0F };
	const uint32_t chunks[] = { 3, 0, 5, 0, 8, 0 };

	for (unsigned int i = 0; i < sizeof(filters) / sizeof(*filters); ++i) {
		const struct rptadv_ffmpeg_graph_config config = {
			.struct_size = sizeof(config),
			.abi_version = RPTADV_FFMPEG_ADAPTER_ABI_VERSION,
			.sample_rate_hz = 48000,
			.maximum_frame_count = 8,
			.filter_description = filters[i],
		};
		struct rptadv_ffmpeg_graph *graph = NULL;
		uint32_t offset = 0;
		assert(descriptor->create(&config, &graph) == RPTADV_FFMPEG_ADAPTER_OK);
		for (unsigned int j = 0; j < sizeof(chunks) / sizeof(*chunks); ++j) {
			const uint32_t count = chunks[j];
			float output[16];
			uint32_t used = 0, generated = 0;
			assert(descriptor->process(graph, count ? input + offset : NULL,
						   count, output, 16, &used, &generated) ==
			       RPTADV_FFMPEG_ADAPTER_OK);
			assert(used == count);
			offset += count;
			if (j == 4) {
				assert(generated == 16);
				assert(memcmp(input, output, sizeof(input)) == 0);
			} else {
				assert(generated == 0);
			}
		}
		descriptor->destroy(graph);
	}
}

/** @brief Verify stateful filters retain the adapter's packed-F32 contract. */
static void test_process_block_stateful_filter(
	const struct rptadv_ffmpeg_adapter_descriptor *descriptor)
{
	const struct rptadv_ffmpeg_graph_config config = {
		.struct_size = sizeof(config),
		.abi_version = RPTADV_FFMPEG_ADAPTER_ABI_VERSION,
		.sample_rate_hz = 48000,
		.maximum_frame_count = 8,
		.filter_description = "bandreject=f=67:t=h:w=10:r=f32",
	};
	const float input[8] = { -1.0F, -0.5F, -0.25F, 0.0F,
				 0.25F, 0.5F, 0.75F, 1.0F };
	float output[8] = { 0.0F };
	struct rptadv_ffmpeg_graph *graph = NULL;

	assert(descriptor->create(&config, &graph) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(descriptor->process_block(graph, input, 8, output) ==
	       RPTADV_FFMPEG_ADAPTER_OK);
	descriptor->destroy(graph);
}

/** @brief Verify double-producing filters are normalized at the F32 boundary. */
static void test_process_block_normalizes_filter_output(
	const struct rptadv_ffmpeg_adapter_descriptor *descriptor)
{
	const struct rptadv_ffmpeg_graph_config config = {
		.struct_size = sizeof(config),
		.abi_version = RPTADV_FFMPEG_ADAPTER_ABI_VERSION,
		.sample_rate_hz = 48000,
		.maximum_frame_count = 960,
		.filter_description =
			"[in]alimiter=limit=0.794328:attack=5:release=100:level=0:latency=0[out]",
	};
	float input[960] = { 0.0F };
	float output[960] = { 0.0F };
	struct rptadv_ffmpeg_graph *graph = NULL;

	assert(descriptor->create(&config, &graph) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(descriptor->process_block(graph, input, 960, output) ==
	       RPTADV_FFMPEG_ADAPTER_OK);
	descriptor->destroy(graph);
}

/** @brief Exercise descriptor discovery, graph creation, processing, and release. */
int main(void)
{
	const struct rptadv_ffmpeg_adapter_descriptor *descriptor;
	const struct rptadv_ffmpeg_graph_config config = {
		.struct_size = sizeof(config),
		.abi_version = RPTADV_FFMPEG_ADAPTER_ABI_VERSION,
		.sample_rate_hz = 48000,
		.maximum_frame_count = 8,
		.filter_description = "volume=0.5",
	};
	struct rptadv_ffmpeg_graph *graph = NULL;
	struct rptadv_ffmpeg_graph *block_graph = NULL;
	const float input[8] = { -1.0F, -0.5F, -0.25F, 0.0F,
				 0.25F, 0.5F, 0.75F, 1.0F };
	float output[8] = { 0.0F };
	uint32_t input_used = 0;
	uint32_t output_generated = 0;

	descriptor = rptadv_ffmpeg_adapter_descriptor();
	assert(descriptor != NULL);
	assert(descriptor->abi_version == RPTADV_FFMPEG_ADAPTER_ABI_VERSION);
	assert(descriptor->struct_size >=
	       RPTADV_FFMPEG_ADAPTER_DESCRIPTOR_V1_MIN_SIZE);
	assert(descriptor->struct_size >=
	       RPTADV_FFMPEG_ADAPTER_DESCRIPTOR_V1_PROCESS_BLOCK_MIN_SIZE);
	assert(strcmp(descriptor->capability_name,
		      RPTADV_FFMPEG_ADAPTER_CAPABILITY) == 0);
	assert(descriptor->create != NULL);
	assert(descriptor->process != NULL);
	assert(descriptor->destroy != NULL);
	assert(descriptor->process_block != NULL);
	assert(descriptor->create(&config, &graph) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(graph != NULL);
	assert(descriptor->process(graph, input, 8, output, 8, &input_used,
			   &output_generated) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(input_used == 8);
	assert(output_generated == 8);
	assert(approximately_equal(output[0], -0.5F));
	assert(approximately_equal(output[7], 0.5F));
	/* A graph keeps one output-draining contract for its lifetime. */
	assert(descriptor->process_block(graph, input, 8, output) ==
	       RPTADV_FFMPEG_ADAPTER_INVALID_ARGUMENT);
	descriptor->destroy(graph);

	assert(descriptor->create(&config, &block_graph) == RPTADV_FFMPEG_ADAPTER_OK);
	assert(block_graph != NULL);
	for (unsigned int iteration = 0; iteration < 32; ++iteration) {
		memset(output, 0, sizeof(output));
		assert(descriptor->process_block(block_graph, input, 8, output) ==
		       RPTADV_FFMPEG_ADAPTER_OK);
		assert(approximately_equal(output[0], -0.5F));
		assert(approximately_equal(output[7], 0.5F));
	}
	assert(descriptor->process_block(block_graph, input, 0, output) ==
	       RPTADV_FFMPEG_ADAPTER_INVALID_ARGUMENT);
	descriptor->destroy(block_graph);
	test_process_block_fifo(descriptor);
	test_partial_frames_and_drain(descriptor);
	test_process_block_stateful_filter(descriptor);
	test_process_block_normalizes_filter_output(descriptor);
	test_buffering_capability(descriptor);
	return 0;
}
