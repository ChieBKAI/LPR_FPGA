#!/usr/bin/env python3
"""Run the fixed-model Catapult image through BAR4.

Requires a programmed LPR SOF, PCIe enumeration, root access to resource4,
and NumPy/OpenCV.
"""
import argparse
import ctypes
import json
import mmap
import struct
import time
from pathlib import Path

import cv2
import numpy as np

CSR=0x90000
TENSOR_BAR_OFFSET = 0x100000
TENSOR_WINDOW_BYTES = 512 * 1024
TENSOR_WINDOW_FLAG = 1
RGB_TENSOR_WINDOW_FLAG = 2
RGB_INPUT_BYTES = 3 * 640 * 640
TENSOR_UPLOAD_CHUNK_BYTES = 64 * 1024
MMIO_WORD = struct.Struct("<I")


class Board:
    def __init__(self,bdf):
        self.file=(Path('/sys/bus/pci/devices')/bdf/'resource4').open('r+b',buffering=0)
        self.mm=mmap.mmap(self.file.fileno(),CSR+4096,access=mmap.ACCESS_WRITE)
        if self.read(0)!=0x4c505234:
            raise RuntimeError('BAR4 does not contain the LPR image (wrong card or firmware)')
        version = self.read(1)
        self.is_rgb = bool(version & RGB_TENSOR_WINDOW_FLAG)
        self.wide_transfer = version >= 0x20000
        self.tensor_window = None
        self.wc_window = None
        self.wc_upload = None
        self.tensor_window_bytes = 2 * 1024 * 1024 if self.is_rgb else TENSOR_WINDOW_BYTES
        self.tensor_uc_base = 0
        if version & TENSOR_WINDOW_FLAG:
            offset = 2 * 1024 * 1024 if self.is_rgb else TENSOR_BAR_OFFSET
            wc_library = Path(__file__).with_name("catapult_mmio.so")
            if self.is_rgb and wc_library.is_file() and RGB_INPUT_BYTES % mmap.PAGESIZE == 0:
                library = ctypes.CDLL(str(wc_library))
                try:
                    with open(self.file.name + "_wc", "r+b", buffering=0) as handle:
                        self.wc_window = mmap.mmap(handle.fileno(), RGB_INPUT_BYTES,
                                                   access=mmap.ACCESS_WRITE, offset=offset)
                except OSError:
                    pass
                if self.wc_window is not None:
                    self.tensor_uc_base = RGB_INPUT_BYTES
                    self.wc_upload = library.catapult_wc_upload
                    self.wc_upload.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
                    self.wc_upload.restype = None
            # Keep WC input pages separate from the uncached output mapping.
            self.tensor_window = mmap.mmap(
                self.file.fileno(), self.tensor_window_bytes - self.tensor_uc_base,
                access=mmap.ACCESS_WRITE, offset=offset + self.tensor_uc_base,
            )
        self.transport = "BAR4 tensor RAM" if self.tensor_window is not None else "BAR4 indirect DDR"
        if self.wc_window is not None:
            self.transport += " with write combining"
        self.clock_hz = self.read(7) or 10_000_000
        if self.tensor_window is None:
            for offset in (0x80000, 0x80010):
                if struct.unpack_from('<I', self.mm, offset)[0] & 3 != 1:
                    raise RuntimeError(f'DDR calibration not successful: BAR4+{offset:#x}')

    def read(self,index):
        return struct.unpack_from('<I',self.mm,CSR+index*4)[0]

    def write(self,index,value):
        struct.pack_into('<I',self.mm,CSR+index*4,value)

    def wait_memory(self):
        deadline=time.monotonic()+5
        while True:
            # Status carries both the sticky error and the host-command pending bit.
            status = self.read(2)
            if status & 8:
                raise RuntimeError('FPGA rejected a command')
            if not status & 4:
                return
            if time.monotonic()>deadline:
                raise TimeoutError('indirect DDR command timed out')

    def upload(self,base,data):
        if base % 4 or len(data) % 4:
            raise ValueError('upload must contain complete aligned words')
        if self.read(2)&1:
            raise RuntimeError('accelerator is busy')
        if self.tensor_window is not None:
            end = base + len(data)
            if base < 0 or end > self.tensor_window_bytes:
                raise ValueError('upload exceeds BAR4 tensor RAM')
            if data:
                for chunk_start in range(0, len(data), TENSOR_UPLOAD_CHUNK_BYTES):
                    chunk_end = min(chunk_start + TENSOR_UPLOAD_CHUNK_BYTES, len(data))
                    chunk = data[chunk_start:chunk_end]
                    tensor_start = base + chunk_start
                    tensor_end = base + chunk_end
                    if tensor_start < self.tensor_uc_base:
                        if tensor_end > self.tensor_uc_base or tensor_start % 16 or len(chunk) % 16:
                            raise ValueError("write-combining upload must contain complete aligned blocks")
                        view = ctypes.c_char.from_buffer(self.wc_window, tensor_start)
                        self.wc_upload(ctypes.addressof(view), chunk, len(chunk))
                        last_word = None
                    else:
                        start_offset = tensor_start - self.tensor_uc_base
                        end_offset = tensor_end - self.tensor_uc_base
                        self.tensor_window[start_offset:end_offset] = chunk
                        last_word = MMIO_WORD.unpack_from(self.tensor_window, end_offset - 4)
                    # Drain posted writes and check each block before it is overwritten.
                    if last_word is not None and last_word != MMIO_WORD.unpack_from(chunk, len(chunk) - 4):
                        raise RuntimeError('BAR4 tensor RAM write did not read back')
            return
        if self.wide_transfer and base % 32 == 0 and len(data) % 32 == 0:
            for offset in range(0, len(data), 32):
                self.write(16, base + offset)
                for word, value in enumerate(struct.unpack_from('<8I', data, offset)):
                    self.write(24 + word, value)
                self.write(18, 3)
                self.wait_memory()
            return
        for i in range(0,len(data),4):
            self.write(16,base+i)
            self.write(17,struct.unpack_from('<I',data,i)[0])
            self.write(18,1)
            self.wait_memory()

    def download(self,base,count):
        if self.tensor_window is not None:
            if base < 0 or count < 0 or base + count > self.tensor_window_bytes:
                raise ValueError('download exceeds BAR4 tensor RAM')
            # Use aligned dword reads. Bulk memcpy can issue PCIe reads the HIP
            # rejects on this host.
            if base < self.tensor_uc_base:
                raise ValueError("readback starts inside the write-combining input window")
            start = (base - self.tensor_uc_base) & ~3
            end = (base - self.tensor_uc_base + count + 3) & ~3
            result = bytearray(end - start)
            for offset in range(start, end, 4):
                value, = MMIO_WORD.unpack_from(self.tensor_window, offset)
                MMIO_WORD.pack_into(result, offset - start, value)
            first_byte = base - self.tensor_uc_base - start
            return bytes(memoryview(result)[first_byte:first_byte + count])
        result=bytearray()
        if self.wide_transfer and base % 32 == 0:
            for offset in range(0, count, 32):
                self.write(16, base + offset)
                self.write(18, 4)
                self.wait_memory()
                result.extend(struct.pack('<8I', *(self.read(word) for word in range(24, 32))))
            return bytes(result[:count])
        for offset in range(0,count,4):
            self.write(16,base+offset)
            self.write(18,2)
            self.wait_memory()
            result.extend(struct.pack('<I',self.read(20)))
        return bytes(result[:count])


    def download_head(self, head, config, branch):
        base, length = head["ddr_offset_bytes"], head["bytes"]
        if not self.is_rgb:
            return self.download(base, length), None
        _, channels, height, width = head["shape_nchw"]
        anchors = len(config["detection"]["anchors_grid_units"][branch])
        fields, spatial = channels // anchors, height * width
        threshold = config["detection"]["confidence_threshold"]
        codes = np.zeros((anchors, fields, spatial), dtype=np.int8)
        candidates = np.zeros((anchors, spatial), dtype=bool)
        cached_words = {}
        for anchor in range(anchors):
            address = base + anchor * fields * spatial
            object_codes = self.download(address + 4 * spatial, spatial)
            codes[anchor, 4] = np.frombuffer(object_codes, dtype=np.int8)
            logits = codes[anchor, 4].astype(np.float32) * head["scale"]
            objectness = 1 / (1 + np.exp(-np.clip(logits, -80, 80)))
            candidates[anchor] = objectness > threshold
            for index in np.flatnonzero(candidates[anchor]):
                for field in (0, 1, 2, 3, 5):
                    byte_address = address + field * spatial + int(index)
                    word = byte_address & ~3
                    if word not in cached_words:
                        cached_words[word] = MMIO_WORD.unpack_from(self.tensor_window, word - self.tensor_uc_base)[0]
                    code = (cached_words[word] >> (8 * (byte_address - word))) & 255
                    codes[anchor, field, index] = code - 256 if code >= 128 else code
        return codes.tobytes(), candidates.reshape(anchors, height, width)


PIXEL_CODES = np.rint(np.arange(256) * (127 / 255)).astype(np.uint8)


def letterbox_geometry(shape, width, height):
    src_height, src_width = shape[:2]
    scale = min(width / src_width, height / src_height)
    resized_width = max(1, round(src_width * scale))
    resized_height = max(1, round(src_height * scale))
    return resized_width, resized_height, (width - resized_width) // 2, (height - resized_height) // 2


def letterbox_gray(image, width, height):
    resized_width, resized_height, left, top = letterbox_geometry(image.shape, width, height)
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    resized = cv2.resize(gray, (resized_width, resized_height), interpolation=cv2.INTER_LINEAR)
    canvas = np.full((height, width), 114, dtype=np.uint8)
    canvas[top:top + resized_height, left:left + resized_width] = resized
    return canvas


def preprocess(image, config):
    _, channels, height, width = config["input"]["shape_nchw"]
    if channels == 3 and config["input"].get("color") == "RGB":
        if config["input"].get("letterbox"):
            w, h, left, top = letterbox_geometry(image.shape, width, height)
            canvas = np.full((height, width, 3), 114, dtype=np.uint8)
            canvas[top:top+h, left:left+w] = cv2.resize(image, (w, h))
        else:
            canvas = cv2.resize(image, (width, height))
        return PIXEL_CODES[cv2.cvtColor(canvas, cv2.COLOR_BGR2RGB)].transpose(2, 0, 1).tobytes()
    if channels != 1:
        raise ValueError("Expected grayscale or RGB FPGA input")
    if config["input"].get("letterbox"):
        resized = letterbox_gray(image, width, height)
    else:
        gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
        resized = cv2.resize(gray, (width, height), interpolation=cv2.INTER_LINEAR)
    return cv2.LUT(resized, PIXEL_CODES).tobytes()


def decode(raw_heads,heads,config,shape,*,candidate_masks=None):
    det=config['detection'];candidates=[]
    for branch,(raw,head) in enumerate(zip(raw_heads,heads)):
        _,channels,h,w=head['shape_nchw'];na=len(det['anchors_grid_units'][branch]);no=channels//na
        logits=np.frombuffer(raw,dtype=np.int8).astype(np.float32)*head['scale']
        logits=logits.reshape(na,no,h,w).transpose(0,2,3,1)
        prob=1/(1+np.exp(-np.clip(logits,-80,80)))
        y,x=np.mgrid[:h,:w];grid=np.stack((x,y),-1)[None]-.5
        stride=np.asarray(det['strides'][branch],dtype=np.float32)
        anchors=np.asarray(det['anchors_grid_units'][branch],dtype=np.float32)*stride
        xy=(prob[...,:2]*2+grid)*stride
        wh=(prob[...,2:4]*2)**2*anchors[:,None,None,:]
        conf=prob[...,4]*prob[...,5]
        boxes=np.concatenate((xy-wh/2,xy+wh/2,conf[...,None]),-1).reshape(-1,5)
        eligible = boxes[:,4] > det['confidence_threshold']
        if candidate_masks is not None and candidate_masks[branch] is not None:
            eligible &= candidate_masks[branch].flatten()
        candidates.extend(boxes[eligible].tolist())
    if not candidates:return []
    boxes=np.asarray(candidates);order=np.argsort(-boxes[:,4]);keep=[]
    while len(order) and len(keep)<det['max_detections']:
        i=order[0];keep.append(i);other=order[1:]
        lo=np.maximum(boxes[i,:2],boxes[other,:2]);hi=np.minimum(boxes[i,2:4],boxes[other,2:4])
        inter=np.maximum(hi-lo,0).prod(axis=1)
        area=(boxes[:,2]-boxes[:,0])*(boxes[:,3]-boxes[:,1])
        iou=inter/(area[i]+area[other]-inter+1e-7)
        order=other[iou<=det['nms_iou_threshold']]
    result=boxes[keep].copy()
    _, _, model_height, model_width = config["input"]["shape_nchw"]
    if config["input"].get("letterbox"):
        resized_width, resized_height, left, top = letterbox_geometry(shape, model_width, model_height)
    else:
        resized_width, resized_height, left, top = model_width, model_height, 0, 0
    result[:,[0,2]] = (result[:,[0,2]] - left) * (shape[1] / resized_width)
    result[:,[1,3]] = (result[:,[1,3]] - top) * (shape[0] / resized_height)
    result[:,[0,2]]=np.clip(result[:,[0,2]],0,shape[1])
    result[:,[1,3]]=np.clip(result[:,[1,3]],0,shape[0])
    result[:,:4]=np.rint(result[:,:4])
    if config["input"].get("letterbox"):
        result = result[(result[:, 2] > result[:, 0]) & (result[:, 3] > result[:, 1])]
    return result.tolist()


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--bdf',required=True,help='PCI function such as 0000:81:00.0')
    p.add_argument('--bundle',type=Path,default=Path(__file__).resolve().parents[1]/'fpga/deploy/int8-p9999-v2')
    p.add_argument('--image',type=Path,required=True)
    p.add_argument('--out',type=Path,default=Path('results/catapult_hardware'))
    p.add_argument('--timeout',type=float,default=7200)
    a=p.parse_args()
    config=json.loads((a.bundle/'runtime_config.json').read_text())
    tensors=json.loads((a.bundle/'tensor_table.json').read_text())
    schedule=json.loads((a.bundle/'operator_schedule.json').read_text())
    heads=[tensors[op['destination']] for op in schedule if op['opcode']==1 and not op['silu']]
    image=cv2.imread(str(a.image))
    if image is None:raise ValueError('cannot decode input image')
    board=Board(a.bdf)
    if board.is_rgb != (config["input"]["shape_nchw"][1] == 3):
        raise RuntimeError("The FPGA input profile does not match the model bundle")
    frame_start=time.perf_counter()
    data=preprocess(image,config)
    if board.read(2)&1:raise RuntimeError('FPGA is already running')
    board.write(8,0)
    board.upload(tensors[0]['ddr_offset_bytes'],data)
    upload_end=time.perf_counter()
    board.write(1,1)
    deadline=time.monotonic()+a.timeout
    while not board.read(2)&2:
        if board.read(2)&8:raise RuntimeError('FPGA command error')
        if time.monotonic()>deadline:raise TimeoutError(f'inference timed out at op {board.read(3)}')
        time.sleep(.001 if board.wide_transfer else .05)
    inference_end=time.perf_counter()
    raw=[]
    for i,head in enumerate(heads):
        data=board.download(head['ddr_offset_bytes'],head['bytes']);raw.append(data)
    boxes=decode(raw,heads,config,image.shape)
    frame_end=time.perf_counter()
    a.out.mkdir(parents=True,exist_ok=True)
    for i, data in enumerate(raw):
        (a.out/f'head{i}.bin').write_bytes(data)
    cycles=board.read(4)+(board.read(5)<<32)
    report={'source':f'Catapult V3 FPGA {board.transport}','bdf':a.bdf,'cycles':cycles,'clock_hz':board.clock_hz,
            'core_seconds':cycles/board.clock_hz,
            'preprocess_upload_seconds':upload_end-frame_start,
            'inference_wait_seconds':inference_end-upload_end,
            'download_decode_seconds':frame_end-inference_end,
            'frame_seconds':frame_end-frame_start,
            'single_image_fps':1/(frame_end-frame_start),
            'writes':board.read(6),'boxes_xyxy_conf':boxes}
    (a.out/'detections.json').write_text(json.dumps(report,indent=2)+'\n')
    for x1,y1,x2,y2,confidence in boxes:
        cv2.rectangle(image,(int(x1),int(y1)),(int(x2),int(y2)),(0,255,0),2)
        cv2.putText(image,f'{confidence:.3f}',(int(x1),max(15,int(y1)-4)),cv2.FONT_HERSHEY_SIMPLEX,.5,(0,255,0),1)
    cv2.imwrite(str(a.out/'detections.jpg'),image)
    print(json.dumps(report,indent=2))


if __name__=='__main__':main()
