/* npu_csr.h - npu_top CSR 오프셋, hardware/src/npu_top.v의 표와 맞춘다 */
#ifndef NPU_CSR_H
#define NPU_CSR_H

#define NPU_ID          0x000   /* 0x4E505531 */
#define NPU_VERSION     0x004
#define NPU_CTRL        0x008   /* 쓰면 1사이클 펄스 */
#define   CTRL_START      (1u << 0)
#define   CTRL_BIAS_LOAD  (1u << 1)
#define   CTRL_ERR_CLR    (1u << 2)
#define   CTRL_CNT_CLR    (1u << 3)
#define NPU_STATUS      0x00C
#define   ST_BUSY         (1u << 0)
#define   ST_DONE         (1u << 1)
#define   ST_BIAS_BUSY    (1u << 2)
#define   ST_BIAS_DONE    (1u << 3)
#define   ST_CALIB        (1u << 4)
#define   ST_RING_EMPTY   (1u << 5)
#define   ST_RING_ERR     (3u << 6)
#define   ST_RRESP_ERR    (1u << 8)
#define   ST_DESC_ERR     (1u << 9)
#define   ST_ERRORS       (ST_RING_ERR | ST_RRESP_ERR | ST_DESC_ERR)
#define NPU_CFG         0x010   /* [4:0] n_active, [8] alloc_en */
#define NPU_BIAS_ADDR   0x014
#define NPU_BIAS_LINES  0x018
#define NPU_L_WADDR(l)  (0x020 + 16 * (l))
#define NPU_L_NOUT(l)   (0x024 + 16 * (l))
#define NPU_L_SHAPE(l)  (0x028 + 16 * (l))  /* tiles, lanes<<8, beats<<16, shift<<24, relu<<31 */
#define NPU_L_BIAS(l)   (0x02C + 16 * (l))
#define NPU_BATCH       0x050
#define NPU_IMG(i)      (0x060 + 4 * (i))
#define NPU_RES(i)      (0x0C0 + 4 * (i))   /* [3:0] class, [15:8] logit, [31] valid */
#define NPU_BATCH_CYC   0x100
#define NPU_WBYTES      0x104
#define NPU_IDMA_CYC    0x108
#define NPU_ROWWAIT     0x10C
#define NPU_TOT_WB_LO   0x110   /* 읽으면 HI 래치 */
#define NPU_TOT_WB_HI   0x114
#define NPU_TOT_BATCH   0x118
#define NPU_TIME_LO     0x140   /* 읽으면 HI 래치 */
#define NPU_TIME_HI     0x144

#define NPU_ID_VALUE    0x4E505531u

#endif
