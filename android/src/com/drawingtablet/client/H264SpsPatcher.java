package com.drawingtablet.client;

import java.util.Arrays;

/**
 * Patches H.264 SPS NAL units that lack VUI parameters (such as Apple VideoToolbox
 * Constrained Baseline output) to append bitstream_restriction parameters declaring
 * max_num_reorder_frames = 0 and max_dec_frame_buffering = max(1, max_num_ref_frames).
 *
 * This prevents Qualcomm OMX hardware decoders from allocating full Level 5.0 DPB
 * queues and holding frames for reordering delay.
 */
final class H264SpsPatcher {
    private static final byte[] START_CODE_4 = {0, 0, 0, 1};

    private H264SpsPatcher() {}

    static byte[] patchSpsWithStartCode(byte[] annexBSps) {
        if (annexBSps == null || annexBSps.length < 4) return annexBSps;
        int scLen = 0;
        if (annexBSps[0] == 0 && annexBSps[1] == 0 && annexBSps[2] == 1) {
            scLen = 3;
        } else if (annexBSps.length >= 5 && annexBSps[0] == 0 && annexBSps[1] == 0 && annexBSps[2] == 0 && annexBSps[3] == 1) {
            scLen = 4;
        }
        if (scLen == 0) return annexBSps;
        byte[] raw = Arrays.copyOfRange(annexBSps, scLen, annexBSps.length);
        byte[] patched = patchSpsNal(raw);
        if (patched == raw) return annexBSps;
        byte[] out = new byte[4 + patched.length];
        System.arraycopy(START_CODE_4, 0, out, 0, 4);
        System.arraycopy(patched, 0, out, 4, patched.length);
        return out;
    }

    static int patchAnnexBKeyframe(byte[] src, int srcLen, byte[] dst) {
        int pos = 0;
        int outPos = 0;
        while (pos < srcLen) {
            int scPos = findStartCode(src, pos, srcLen);
            if (scPos < 0) break;
            int scLen = (scPos + 3 < srcLen && src[scPos + 2] == 0 && src[scPos + 3] == 1) ? 4 : 3;
            int nalStart = scPos + scLen;
            int nextSc = findStartCode(src, nalStart, srcLen);
            int nalEnd = (nextSc >= 0) ? nextSc : srcLen;
            if (nalStart >= nalEnd) break;

            int nalType = src[nalStart] & 0x1F;
            if (nalType == 7) {
                byte[] rawSps = Arrays.copyOfRange(src, nalStart, nalEnd);
                byte[] patched = patchSpsNal(rawSps);
                if (outPos + 4 + patched.length > dst.length) return -1;
                System.arraycopy(START_CODE_4, 0, dst, outPos, 4);
                outPos += 4;
                System.arraycopy(patched, 0, dst, outPos, patched.length);
                outPos += patched.length;
            } else {
                int chunkLen = nalEnd - scPos;
                if (outPos + chunkLen > dst.length) return -1;
                System.arraycopy(src, scPos, dst, outPos, chunkLen);
                outPos += chunkLen;
            }
            pos = nalEnd;
        }
        return outPos > 0 ? outPos : -1;
    }

    static byte[] patchSpsNal(byte[] nal) {
        if (nal == null || nal.length < 5 || (nal[0] & 0x1F) != 7) {
            return nal;
        }
        try {
            byte[] rbsp = unescapeRbsp(nal, 1, nal.length);
            BitReader r = new BitReader(rbsp);

            int profileIdc = r.readBits(8);
            r.readBits(8); // constraint flags + reserved
            r.readBits(8); // level_idc
            r.readUE();    // seq_parameter_set_id

            if (isHighProfile(profileIdc)) {
                int chromaFormatIdc = r.readUE();
                if (chromaFormatIdc == 3) {
                    r.readBit(); // separate_colour_plane_flag
                }
                r.readUE(); // bit_depth_luma_minus8
                r.readUE(); // bit_depth_chroma_minus8
                r.readBit(); // qpprime_y_zero_transform_bypass_flag
                int scalingMatrixPresent = r.readBit();
                if (scalingMatrixPresent == 1) {
                    int listCount = (chromaFormatIdc != 3) ? 8 : 12;
                    for (int i = 0; i < listCount; i++) {
                        if (r.readBit() == 1) {
                            skipScalingList(r, i < 6 ? 16 : 64);
                        }
                    }
                }
            }

            r.readUE(); // log2_max_frame_num_minus4
            int picOrderCntType = r.readUE();
            if (picOrderCntType == 0) {
                r.readUE(); // log2_max_pic_order_cnt_lsb_minus4
            } else if (picOrderCntType == 1) {
                r.readBit(); // delta_pic_order_always_zero_flag
                r.readSE();  // offset_for_non_ref_pic
                r.readSE();  // offset_for_top_to_bottom_field
                int cycleLen = r.readUE();
                for (int i = 0; i < cycleLen; i++) {
                    r.readSE();
                }
            }

            int maxNumRefFrames = r.readUE();
            r.readBit(); // gaps_in_frame_num_value_allowed_flag
            r.readUE();  // pic_width_in_mbs_minus1
            r.readUE();  // pic_height_in_map_units_minus1
            int frameMbsOnly = r.readBit();
            if (frameMbsOnly == 0) {
                r.readBit(); // mb_adaptive_frame_field_flag
            }
            r.readBit(); // direct_8x8_inference_flag
            if (r.readBit() == 1) { // frame_cropping_flag
                r.readUE();
                r.readUE();
                r.readUE();
                r.readUE();
            }

            int vuiBitPos = r.bitPos;
            int vuiPresent = r.readBit();
            if (vuiPresent == 1) {
                // Already contains VUI parameters; leave untouched.
                return nal;
            }

            BitWriter w = new BitWriter(rbsp.length + 16);
            for (int i = 0; i < vuiBitPos; i++) {
                int b = (rbsp[i >>> 3] >>> (7 - (i & 7))) & 1;
                w.writeBit(b);
            }

            // vui_parameters_present_flag = 1
            w.writeBit(1);
            // aspect_ratio, overscan, video_signal_type, chroma_loc, timing, nal_hrd, vcl_hrd, pic_struct = 0
            for (int i = 0; i < 8; i++) {
                w.writeBit(0);
            }
            // bitstream_restriction_flag = 1
            w.writeBit(1);
            // motion_vectors_over_pic_boundaries_flag = 1
            w.writeBit(1);
            w.writeUE(0);  // max_bytes_per_pic_denom
            w.writeUE(0);  // max_bits_per_mb_denom
            w.writeUE(15); // log2_max_mv_length_horizontal
            w.writeUE(15); // log2_max_mv_length_vertical
            w.writeUE(0);  // max_num_reorder_frames = 0
            w.writeUE(Math.max(1, maxNumRefFrames)); // max_dec_frame_buffering
            // rbsp_trailing_bits
            w.writeBit(1);
            w.padToByte();

            byte[] newRbsp = w.toByteArray();
            return escapeRbsp(nal[0], newRbsp);
        } catch (RuntimeException e) {
            return nal;
        }
    }

    private static boolean isHighProfile(int p) {
        return p == 100 || p == 110 || p == 122 || p == 244 || p == 44 ||
               p == 83 || p == 86 || p == 118 || p == 128 || p == 138 ||
               p == 139 || p == 134 || p == 135;
    }

    private static void skipScalingList(BitReader r, int size) {
        int lastScale = 8;
        int nextScale = 8;
        for (int j = 0; j < size; j++) {
            if (nextScale != 0) {
                int deltaScale = r.readSE();
                nextScale = (lastScale + deltaScale + 256) % 256;
            }
            lastScale = (nextScale == 0) ? lastScale : nextScale;
        }
    }

    private static int findStartCode(byte[] buf, int from, int len) {
        for (int i = from; i + 2 < len; i++) {
            if (buf[i] == 0 && buf[i + 1] == 0) {
                if (buf[i + 2] == 1) return i;
                if (i + 3 < len && buf[i + 2] == 0 && buf[i + 3] == 1) return i;
            }
        }
        return -1;
    }

    private static byte[] unescapeRbsp(byte[] src, int start, int end) {
        byte[] tmp = new byte[end - start];
        int out = 0;
        int zeros = 0;
        for (int i = start; i < end; i++) {
            int b = src[i] & 0xFF;
            if (zeros >= 2 && b == 3) {
                zeros = 0;
                continue;
            }
            tmp[out++] = (byte) b;
            zeros = (b == 0) ? (zeros + 1) : 0;
        }
        return Arrays.copyOf(tmp, out);
    }

    private static byte[] escapeRbsp(byte nalHeader, byte[] rbsp) {
        byte[] tmp = new byte[1 + rbsp.length + rbsp.length / 2 + 2];
        int out = 0;
        tmp[out++] = nalHeader;
        int zeros = 0;
        for (byte value : rbsp) {
            int b = value & 0xFF;
            if (zeros >= 2 && b <= 3) {
                tmp[out++] = 3;
                zeros = 0;
            }
            tmp[out++] = (byte) b;
            zeros = (b == 0) ? (zeros + 1) : 0;
        }
        return Arrays.copyOf(tmp, out);
    }

    private static final class BitReader {
        private final byte[] data;
        int bitPos;

        BitReader(byte[] data) {
            this.data = data;
        }

        int readBit() {
            int byteIdx = bitPos >>> 3;
            if (byteIdx >= data.length) throw new IllegalStateException("SPS truncated");
            int bit = (data[byteIdx] >>> (7 - (bitPos & 7))) & 1;
            bitPos++;
            return bit;
        }

        int readBits(int n) {
            int v = 0;
            for (int i = 0; i < n; i++) {
                v = (v << 1) | readBit();
            }
            return v;
        }

        int readUE() {
            int zeros = 0;
            while (readBit() == 0) {
                zeros++;
                if (zeros > 31) throw new IllegalStateException("SPS invalid ue(v)");
            }
            if (zeros == 0) return 0;
            return ((1 << zeros) - 1) + readBits(zeros);
        }

        int readSE() {
            int codeNum = readUE();
            int mag = (codeNum + 1) >>> 1;
            return ((codeNum & 1) == 1) ? mag : -mag;
        }
    }

    private static final class BitWriter {
        private byte[] data;
        private int bitPos;

        BitWriter(int capBytes) {
            this.data = new byte[Math.max(16, capBytes)];
        }

        void writeBit(int bit) {
            int byteIdx = bitPos >>> 3;
            if (byteIdx >= data.length) {
                data = Arrays.copyOf(data, data.length * 2);
            }
            if ((bit & 1) != 0) {
                data[byteIdx] |= (byte) (1 << (7 - (bitPos & 7)));
            }
            bitPos++;
        }

        void writeUE(int val) {
            int codeNum = val + 1;
            int len = 32 - Integer.numberOfLeadingZeros(codeNum);
            for (int i = 0; i < len - 1; i++) {
                writeBit(0);
            }
            for (int i = len - 1; i >= 0; i--) {
                writeBit((codeNum >>> i) & 1);
            }
        }

        void padToByte() {
            while ((bitPos & 7) != 0) {
                writeBit(0);
            }
        }

        byte[] toByteArray() {
            return Arrays.copyOf(data, (bitPos + 7) >>> 3);
        }
    }
}
