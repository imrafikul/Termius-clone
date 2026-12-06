import type { SerialOpenOptions, SerialPortInfoLike, SerialPortLike, SerialSignalsLike } from './serialConsole';

/**
 * Pure-TypeScript Driverless WebUSB Serial Console Engine for PC (Windows / Linux / macOS / Chrome / Edge).
 *
 * Mirrors our native Android UsbConsoleBridge.kt userspace UART driver — talks directly to USB hardware
 * via browser `navigator.usb` without requiring OS COM port drivers for:
 *   - FTDI (FT232R, FT232H, FT232RNL, FT2232, FT4232, FT231X) with 2-byte status header stripping
 *   - WCH CH340 / CH340C / CH340G / CH340K / CH341 / CH9102 / CH343
 *   - Silicon Labs CP2102 / CP2102N / CP2104 / CP2105 / CP2108
 *   - Prolific PL2303 (Legacy HXA/TA + Modern HXN/GL/GS/GC)
 *   - Universal USB CDC-ACM (Cisco, Huawei, Juniper, Arista, MikroTik, Type-C to RJ45)
 */

interface UsbEndpointLike {
  endpointNumber: number;
  direction: 'in' | 'out';
  type: 'bulk' | 'interrupt' | 'isochronous';
  packetSize: number;
}

interface UsbAlternateInterfaceLike {
  alternateSetting: number;
  interfaceClass: number;
  interfaceSubclass: number;
  interfaceProtocol: number;
  endpoints: UsbEndpointLike[];
}

interface UsbInterfaceLike {
  interfaceNumber: number;
  alternate: UsbAlternateInterfaceLike;
  alternates: UsbAlternateInterfaceLike[];
}

interface UsbConfigurationLike {
  configurationValue: number;
  interfaces: UsbInterfaceLike[];
}

interface UsbTransferInResultLike {
  status: 'ok' | 'stall' | 'babble';
  data?: DataView;
}

interface UsbDeviceLike {
  vendorId: number;
  productId: number;
  productName?: string;
  manufacturerName?: string;
  opened: boolean;
  configuration: UsbConfigurationLike | null;
  configurations: UsbConfigurationLike[];
  open: () => Promise<void>;
  close: () => Promise<void>;
  selectConfiguration: (configurationValue: number) => Promise<void>;
  claimInterface: (interfaceNumber: number) => Promise<void>;
  releaseInterface: (interfaceNumber: number) => Promise<void>;
  controlTransferOut: (
    setup: {
      requestType: 'standard' | 'class' | 'vendor';
      recipient: 'device' | 'interface' | 'endpoint' | 'other';
      request: number;
      value: number;
      index: number;
    },
    data?: BufferSource
  ) => Promise<{ status: string; bytesWritten: number }>;
  controlTransferIn: (
    setup: {
      requestType: 'standard' | 'class' | 'vendor';
      recipient: 'device' | 'interface' | 'endpoint' | 'other';
      request: number;
      value: number;
      index: number;
    },
    length: number
  ) => Promise<UsbTransferInResultLike>;
  transferIn: (endpointNumber: number, length: number) => Promise<UsbTransferInResultLike>;
  transferOut: (endpointNumber: number, data: BufferSource) => Promise<{ status: string; bytesWritten: number }>;
}

interface NavigatorUsbLike {
  requestDevice: (options: {
    filters: Array<{
      vendorId?: number;
      productId?: number;
      classCode?: number;
      subclassCode?: number;
      protocolCode?: number;
    }>;
  }) => Promise<UsbDeviceLike>;
  getDevices: () => Promise<UsbDeviceLike[]>;
}

type WebUsbChipFamily = 'FTDI' | 'CH34X' | 'CP210X' | 'PL2303' | 'CDC_ACM' | 'GENERIC_BULK';

const VID_FTDI = 0x0403;
const VID_WCH = 0x1a86;
const VID_CP210X = 0x10c4;
const VID_PROLIFIC = 0x067b;
const VID_CISCO = 0x05a6;
const VID_HUAWEI = 0x12d1;
const VID_CYPRESS = 0x04b4;
const VID_MICROCHIP = 0x04d8;

const WEBUSB_FILTERS = [
  { vendorId: VID_FTDI },
  { vendorId: VID_WCH },
  { vendorId: VID_CP210X },
  { vendorId: VID_PROLIFIC },
  { vendorId: VID_CISCO },
  { vendorId: VID_HUAWEI },
  { vendorId: VID_CYPRESS },
  { vendorId: VID_MICROCHIP },
  { vendorId: 0x2341 }, // Arduino / CDC
  { vendorId: 0x2a03 },
  { classCode: 0x02 }, // USB Communications Class (CDC-ACM)
  { classCode: 0xef, subclassCode: 0x02, protocolCode: 0x01 }, // Composite IAD CDC
  { classCode: 0xff }, // Vendor-Specific USB-UART
];

function getNavigatorUsb(): NavigatorUsbLike | null {
  if (typeof navigator === 'undefined') return null;
  const nav = navigator as unknown as { usb?: NavigatorUsbLike };
  return nav.usb ?? null;
}

export function isWebUsbSupported(): boolean {
  return getNavigatorUsb() !== null;
}

function hasCdcCommInterface(config: UsbConfigurationLike | null): boolean {
  if (!config) return false;
  return config.interfaces.some((iface) =>
    iface.alternates.some((alt) => alt.interfaceClass === 0x02)
  );
}

function detectWebUsbChip(
  device: UsbDeviceLike,
  config: UsbConfigurationLike | null
): { family: WebUsbChipFamily; label: string } {
  const vid = device.vendorId;
  const pid = device.productId;
  switch (vid) {
    case VID_FTDI:
      return { family: 'FTDI', label: 'FTDI USB-Serial (Driverless WebUSB)' };
    case VID_WCH:
      if (hasCdcCommInterface(config)) {
        return { family: 'CDC_ACM', label: 'WCH CH9102/CH343 (Driverless WebUSB)' };
      }
      return { family: 'CH34X', label: 'WCH CH340/CH341 (Driverless WebUSB)' };
    case VID_CP210X:
      return { family: 'CP210X', label: 'Silicon Labs CP210x (Driverless WebUSB)' };
    case VID_PROLIFIC: {
      const isHxn = [0x23a3, 0x23b3, 0x23c3, 0x23d3, 0x23e3, 0x23f3].includes(pid);
      return {
        family: 'PL2303',
        label: isHxn ? 'Prolific PL2303HXN/GL (Driverless WebUSB)' : 'Prolific PL2303 (Driverless WebUSB)',
      };
    }
    case VID_CISCO:
      return { family: 'CDC_ACM', label: 'Cisco USB Console (Driverless WebUSB)' };
    case VID_HUAWEI:
      return { family: 'CDC_ACM', label: 'Huawei USB Console (Driverless WebUSB)' };
    default:
      if (hasCdcCommInterface(config)) {
        return { family: 'CDC_ACM', label: 'USB CDC-ACM Console (Driverless WebUSB)' };
      }
      return { family: 'GENERIC_BULK', label: 'Universal USB-Serial (Driverless WebUSB)' };
  }
}

function stripFtdiStatusBytes(raw: Uint8Array, packetSize: number): Uint8Array {
  if (raw.length <= 2) return new Uint8Array(0);
  const step = Math.max(packetSize, 64);
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (let offset = 0; offset < raw.length; offset += step) {
    const end = Math.min(offset + step, raw.length);
    if (end - offset > 2) {
      const slice = raw.subarray(offset + 2, end);
      chunks.push(slice);
      total += slice.length;
    }
  }
  if (total === 0) return new Uint8Array(0);
  const out = new Uint8Array(total);
  let pos = 0;
  for (const c of chunks) {
    out.set(c, pos);
    pos += c.length;
  }
  return out;
}

export class WebUsbSerialPort implements SerialPortLike {
  private device: UsbDeviceLike;
  private chip: WebUsbChipFamily = 'CDC_ACM';
  public chipLabel = 'Driverless WebUSB';
  private controlIfaceNum = 0;
  private dataIfaceNum = 0;
  private epIn = 0;
  private epOut = 0;
  private epInPacketSize = 64;
  private isOpen = false;
  private currentOptions: SerialOpenOptions = { baudRate: 9600, dataBits: 8, stopBits: 1, parity: 'none' };

  public readable: ReadableStream<Uint8Array> | null = null;
  public writable: WritableStream<Uint8Array> | null = null;

  constructor(device: UsbDeviceLike) {
    this.device = device;
  }

  getInfo(): SerialPortInfoLike {
    return {
      usbVendorId: this.device.vendorId,
      usbProductId: this.device.productId,
    };
  }

  getProductLabel(): string {
    const vidHex = `0x${this.device.vendorId.toString(16).toUpperCase().padStart(4, '0')}`;
    const pidHex = `0x${this.device.productId.toString(16).toUpperCase().padStart(4, '0')}`;
    const prod = (this.device.productName || '').trim();
    return prod ? `${prod} — ${this.chipLabel} [${vidHex}:${pidHex}]` : `${this.chipLabel} [${vidHex}:${pidHex}]`;
  }

  async open(options: SerialOpenOptions): Promise<void> {
    this.currentOptions = {
      baudRate: options.baudRate || 9600,
      dataBits: options.dataBits ?? 8,
      stopBits: options.stopBits ?? 1,
      parity: options.parity ?? 'none',
    };

    if (!this.device.opened) {
      await this.device.open();
    }
    if (!this.device.configuration && this.device.configurations.length > 0) {
      await this.device.selectConfiguration(this.device.configurations[0].configurationValue);
    }

    const config = this.device.configuration;
    if (!config) {
      throw new Error('USB device has no active configuration.');
    }

    const detected = detectWebUsbChip(this.device, config);
    this.chip = detected.family;
    this.chipLabel = detected.label;

    let ctrlNum: number | null = null;
    let dataNum: number | null = null;
    let inEp: UsbEndpointLike | null = null;
    let outEp: UsbEndpointLike | null = null;

    for (const iface of config.interfaces) {
      const alt = iface.alternate || iface.alternates[0];
      if (!alt) continue;
      if (ctrlNum === null && alt.interfaceClass === 0x02) {
        ctrlNum = iface.interfaceNumber;
      }
      let foundIn: UsbEndpointLike | null = null;
      let foundOut: UsbEndpointLike | null = null;
      for (const ep of alt.endpoints) {
        if (ep.type === 'bulk') {
          if (ep.direction === 'in' && !foundIn) foundIn = ep;
          if (ep.direction === 'out' && !foundOut) foundOut = ep;
        }
      }
      if (foundIn && foundOut && dataNum === null) {
        dataNum = iface.interfaceNumber;
        inEp = foundIn;
        outEp = foundOut;
      }
    }

    if (dataNum === null || !inEp || !outEp) {
      throw new Error('Selected USB device does not expose Bulk IN/OUT serial endpoints.');
    }

    this.dataIfaceNum = dataNum;
    this.controlIfaceNum = ctrlNum ?? dataNum;
    this.epIn = inEp.endpointNumber;
    this.epOut = outEp.endpointNumber;
    this.epInPacketSize = Math.max(inEp.packetSize || 64, 64);

    if (ctrlNum !== null && ctrlNum !== dataNum) {
      try {
        await this.device.claimInterface(ctrlNum);
      } catch {
        // Some OS stacks auto-bind control interface; continue claiming data interface
      }
    }
    await this.device.claimInterface(dataNum);

    await this.configureChipHardware(this.currentOptions);
    this.isOpen = true;

    // Build ReadableStream backed by WebUSB transferIn
    const self = this;
    this.readable = new ReadableStream<Uint8Array>({
      async pull(controller) {
        while (self.isOpen) {
          try {
            const readLen = Math.min(self.epInPacketSize * 4, 2048);
            const res = await self.device.transferIn(self.epIn, readLen);
            if (!self.isOpen) {
              controller.close();
              return;
            }
            if (res.status === 'ok' && res.data && res.data.byteLength > 0) {
              const raw = new Uint8Array(res.data.buffer, res.data.byteOffset, res.data.byteLength);
              const clean =
                self.chip === 'FTDI' ? stripFtdiStatusBytes(raw, self.epInPacketSize) : raw;
              if (clean.length > 0) {
                controller.enqueue(clean);
                return;
              }
            }
          } catch (err) {
            if (self.isOpen) {
              controller.error(err);
            } else {
              try {
                controller.close();
              } catch {
                // ignore
              }
            }
            return;
          }
        }
        try {
          controller.close();
        } catch {
          // ignore
        }
      },
      cancel() {
        self.isOpen = false;
      },
    });

    // Build WritableStream backed by WebUSB transferOut
    this.writable = new WritableStream<Uint8Array>({
      async write(chunk) {
        if (!self.isOpen || !chunk || chunk.length === 0) return;
        const payload = new Uint8Array(chunk.byteLength);
        payload.set(chunk);
        await self.device.transferOut(self.epOut, payload);
      },
    });
  }

  private parityCode(parity?: 'none' | 'even' | 'odd'): number {
    if (parity === 'odd') return 1;
    if (parity === 'even') return 2;
    return 0;
  }

  private async configureChipHardware(opts: SerialOpenOptions): Promise<void> {
    const baud = Math.max(300, opts.baudRate || 9600);
    const dataBits = opts.dataBits ?? 8;
    const stopBits = opts.stopBits ?? 1;
    const parity = this.parityCode(opts.parity);

    if (this.chip === 'FTDI') {
      const ch = this.dataIfaceNum + 1;
      const multiPort = (this.device.configuration?.interfaces.length || 1) > 1;
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x00, value: 0x0000, index: ch });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x00, value: 0x0001, index: ch });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x00, value: 0x0002, index: ch });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x02, value: 0x0000, index: ch });

      const fracCode = [0, 3, 2, 4, 1, 5, 6, 7];
      const divisor8 = Math.floor((24_000_000 + baud / 2) / baud);
      const intDiv = divisor8 >> 3;
      const fracIdx = divisor8 & 7;
      const encoded = intDiv | (fracCode[fracIdx] << 14);
      const val = encoded & 0xffff;
      const highBits = (encoded >>> 16) & 0xff;
      const idx = multiPort ? ((highBits << 8) | ch) : highBits;

      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x03, value: val, index: idx });
      const lineCfg = this.ftdiLineConfig(dataBits, stopBits, parity);
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x04, value: lineCfg, index: ch });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0303, index: ch });
      return;
    }

    if (this.chip === 'CH34X') {
      await this.device.controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x5f, value: 0, index: 0 }, 2).catch(() => {});
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0xa1, value: 0, index: 0 });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0xa1, value: 0xc29c, index: 0xb2b9 });

      let lcr = 0xc0 | (dataBits === 7 ? 0x02 : 0x03);
      if (stopBits === 2) lcr |= 0x04;
      if (parity === 1) lcr |= 0x08;
      if (parity === 2) lcr |= 0x18;
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x9a, value: 0x2518, index: lcr });

      let factor = Math.floor(1532620800 / baud);
      let divisor = 3;
      while (factor > 0xfff0 && divisor > 0) {
        factor >>= 3;
        divisor--;
      }
      factor = 0x10000 - factor;
      const a = (factor & 0xff00) | divisor | 0x80;
      const b = factor & 0x00ff;

      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x9a, value: 0x1312, index: a });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x9a, value: 0x0f2c, index: b });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x9a, value: 0x2727, index: 0x0000 });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0xa4, value: 0x009f, index: 0x0000 });
      return;
    }

    if (this.chip === 'CP210X') {
      const idx = this.dataIfaceNum;
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'interface', request: 0x00, value: 0x0001, index: idx });
      const baudBuf = new Uint8Array(4);
      new DataView(baudBuf.buffer).setUint32(0, baud, true);
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'interface', request: 0x1e, value: 0x0000, index: idx }, baudBuf);
      const stopCode = stopBits === 2 ? 0x02 : 0x00;
      const lineCtl = (dataBits << 8) | (parity << 4) | stopCode;
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'interface', request: 0x03, value: lineCtl, index: idx });
      await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'interface', request: 0x07, value: 0x0303, index: idx });
      return;
    }

    if (this.chip === 'PL2303') {
      const isHxn = [0x23a3, 0x23b3, 0x23c3, 0x23d3, 0x23e3, 0x23f3].includes(this.device.productId);
      if (isHxn) {
        await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x80, value: 0x0007, index: 0x0003 }).catch(() => {});
        await this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x80, value: 0x000a, index: 0x0000 }).catch(() => {});
      } else {
        const legacyOps: Array<() => Promise<unknown>> = [
          () => this.device.controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x8484, index: 0 }, 1),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0404, index: 0 }),
          () => this.device.controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x8484, index: 0 }, 1),
          () => this.device.controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x8383, index: 0 }, 1),
          () => this.device.controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x8484, index: 0 }, 1),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0404, index: 1 }),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0000, index: 1 }),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0001, index: 0 }),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0002, index: 0x0044 }),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0008, index: 0 }),
          () => this.device.controlTransferOut({ requestType: 'vendor', recipient: 'device', request: 0x01, value: 0x0009, index: 0 }),
        ];
        for (const op of legacyOps) {
          await op().catch(() => {});
        }
      }
      // Fall through to standard CDC SET_LINE_CODING + SET_CONTROL_LINE_STATE
    }

    // Standard USB CDC-ACM (also used by PL2303, Cisco, Huawei, CH9102/CH343, Generic)
    const lineCoding = new Uint8Array(7);
    new DataView(lineCoding.buffer).setUint32(0, baud, true);
    lineCoding[4] = stopBits === 2 ? 2 : 0;
    lineCoding[5] = parity;
    lineCoding[6] = dataBits;

    await this.device
      .controlTransferOut(
        { requestType: 'class', recipient: 'interface', request: 0x20, value: 0x0000, index: this.controlIfaceNum },
        lineCoding
      )
      .catch(() => {});

    await this.device
      .controlTransferOut({
        requestType: 'class',
        recipient: 'interface',
        request: 0x22,
        value: 0x0003,
        index: this.controlIfaceNum,
      })
      .catch(() => {});
  }

  private ftdiLineConfig(dataBits: number, stopBits: number, parity: number): number {
    const par = parity === 1 ? 0x0100 : parity === 2 ? 0x0200 : 0x0000;
    const stop = stopBits === 2 ? 0x1000 : 0x0000;
    return dataBits | par | stop;
  }

  async setSignals(signals: SerialSignalsLike): Promise<void> {
    if (!this.isOpen) return;
    if (typeof signals.break === 'boolean') {
      const on = signals.break;
      if (this.chip === 'FTDI') {
        const ch = this.dataIfaceNum + 1;
        const cfg = this.ftdiLineConfig(
          this.currentOptions.dataBits ?? 8,
          this.currentOptions.stopBits ?? 1,
          this.parityCode(this.currentOptions.parity)
        );
        await this.device.controlTransferOut({
          requestType: 'vendor',
          recipient: 'device',
          request: 0x04,
          value: on ? cfg | 0x4000 : cfg,
          index: ch,
        });
      } else if (this.chip === 'CP210X') {
        await this.device.controlTransferOut({
          requestType: 'vendor',
          recipient: 'interface',
          request: 0x05,
          value: on ? 0x0001 : 0x0000,
          index: this.dataIfaceNum,
        });
      } else if (this.chip === 'CH34X') {
        const res = await this.device
          .controlTransferIn({ requestType: 'vendor', recipient: 'device', request: 0x95, value: 0x1805, index: 0 }, 2)
          .catch(() => null);
        if (res?.data && res.data.byteLength >= 2) {
          const r0 = res.data.getUint8(0);
          const r1 = res.data.getUint8(1);
          const val = on ? ((r1 & 0xbf) << 8) | (r0 & 0xfe) : ((r1 | 0x40) << 8) | (r0 | 0x01);
          await this.device.controlTransferOut({
            requestType: 'vendor',
            recipient: 'device',
            request: 0x9a,
            value: 0x1805,
            index: val,
          });
        }
      } else {
        await this.device.controlTransferOut({
          requestType: 'class',
          recipient: 'interface',
          request: 0x23,
          value: on ? 0xffff : 0x0000,
          index: this.controlIfaceNum,
        });
      }
      return;
    }

    // DTR / RTS update
    const dtr = signals.dataTerminalReady !== false;
    const rts = signals.requestToSend !== false;
    if (this.chip === 'FTDI') {
      const val = 0x0300 | (dtr ? 0x01 : 0) | (rts ? 0x02 : 0);
      await this.device.controlTransferOut({
        requestType: 'vendor',
        recipient: 'device',
        request: 0x01,
        value: val,
        index: this.dataIfaceNum + 1,
      });
    } else if (this.chip === 'CH34X') {
      const val = (~((dtr ? 0x20 : 0) | (rts ? 0x40 : 0))) & 0xff;
      await this.device.controlTransferOut({
        requestType: 'vendor',
        recipient: 'device',
        request: 0xa4,
        value: val,
        index: 0,
      });
    } else if (this.chip === 'CP210X') {
      const val = 0x0300 | (dtr ? 0x01 : 0) | (rts ? 0x02 : 0);
      await this.device.controlTransferOut({
        requestType: 'vendor',
        recipient: 'interface',
        request: 0x07,
        value: val,
        index: this.dataIfaceNum,
      });
    } else {
      const val = (dtr ? 0x01 : 0) | (rts ? 0x02 : 0);
      await this.device.controlTransferOut({
        requestType: 'class',
        recipient: 'interface',
        request: 0x22,
        value: val,
        index: this.controlIfaceNum,
      });
    }
  }

  async close(): Promise<void> {
    this.isOpen = false;
    try {
      if (this.chip === 'CP210X') {
        await this.device.controlTransferOut({
          requestType: 'vendor',
          recipient: 'interface',
          request: 0x00,
          value: 0x0000,
          index: this.dataIfaceNum,
        });
      }
    } catch {
      // ignore
    }
    try {
      await this.device.releaseInterface(this.dataIfaceNum);
    } catch {
      // ignore
    }
    if (this.controlIfaceNum !== this.dataIfaceNum) {
      try {
        await this.device.releaseInterface(this.controlIfaceNum);
      } catch {
        // ignore
      }
    }
    try {
      await this.device.close();
    } catch {
      // ignore
    }
  }
}

export async function requestWebUsbSerialPort(): Promise<WebUsbSerialPort> {
  const usb = getNavigatorUsb();
  if (!usb) {
    throw new Error('WebUSB API is not supported in this browser.');
  }
  const device = await usb.requestDevice({ filters: WEBUSB_FILTERS });
  return new WebUsbSerialPort(device);
}
