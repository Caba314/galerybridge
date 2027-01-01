import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

const NONCE_BYTES: number = 12;
const TAG_BYTES: number = 16;

export class E2eeCrypto {
  static hexToBytes(hex: string): Uint8Array | null {
    const clean: string = hex.trim().toLowerCase();
    if (clean.length !== 64) {
      return null;
    }
    const out: Uint8Array = new Uint8Array(32);
    for (let i: number = 0; i < 32; i++) {
      const byteVal: number = parseInt(clean.substring(i * 2, i * 2 + 2), 16);
      if (Number.isNaN(byteVal)) {
        return null;
      }
      out[i] = byteVal;
    }
    return out;
  }

  static bytesToHex(bytes: Uint8Array): string {
    let hex: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      const h: string = bytes[i].toString(16);
      hex += h.length === 1 ? `0${h}` : h;
    }
    return hex;
  }

  static utf8ToBytes(text: string): Uint8Array {
    const encoder: util.TextEncoder = new util.TextEncoder();
    return encoder.encodeInto(text);
  }

  /**
   * Wire format matching Android E2eeCrypto.kt & iOS CryptoKit:
   *   [12-byte random nonce][AES-256-GCM ciphertext][16-byte GCM authTag]
   *   AAD = UTF-8("$transferId|$chunkIndex")
   */
  static async encryptChunk(
    keyHex: string,
    transferId: string,
    chunkIndex: number,
    plaintext: Uint8Array
  ): Promise<Uint8Array> {
    const keyBytes: Uint8Array | null = E2eeCrypto.hexToBytes(keyHex);
    if (!keyBytes) {
      throw new Error('Invalid E2EE key');
    }

    const rand: cryptoFramework.Random = cryptoFramework.createRandom();
    const ivBlob: cryptoFramework.DataBlob = await rand.generateRandom(NONCE_BYTES);
    const aadBytes: Uint8Array = E2eeCrypto.utf8ToBytes(`${transferId}|${chunkIndex}`);

    const gcmParams: cryptoFramework.GcmParamsSpec = {
      iv: ivBlob,
      aad: { data: aadBytes },
      authTag: { data: new Uint8Array(TAG_BYTES) },
      algName: 'GcmParamsSpec'
    };

    const symKeyGen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES256');
    const symKey: cryptoFramework.SymKey = await symKeyGen.convertKey({ data: keyBytes });

    const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES256|GCM|NoPadding');
    await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, symKey, gcmParams);

    let cipherPart: Uint8Array = new Uint8Array(0);
    if (plaintext.length > 0) {
      const updateOut: cryptoFramework.DataBlob | null = await cipher.update({ data: plaintext });
      if (updateOut && updateOut.data) {
        cipherPart = updateOut.data;
      }
    }
    const finalTag: cryptoFramework.DataBlob | null = await cipher.doFinal(null);
    const tagBytes: Uint8Array = (finalTag && finalTag.data) ? finalTag.data : new Uint8Array(TAG_BYTES);

    const out: Uint8Array = new Uint8Array(NONCE_BYTES + cipherPart.length + tagBytes.length);
    out.set(ivBlob.data, 0);
    out.set(cipherPart, NONCE_BYTES);
    out.set(tagBytes, NONCE_BYTES + cipherPart.length);
    return out;
  }

  static async sha256File(fd: number, fileSize: number): Promise<string> {
    const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
    const bufSize: number = 2 * 1024 * 1024;
    const rawBuf: ArrayBuffer = new ArrayBuffer(bufSize);
    let offset: number = 0;

    while (offset < fileSize) {
      const toRead: number = Math.min(bufSize, fileSize - offset);
      const bytesRead: number = fs.readSync(fd, rawBuf, { offset: offset, length: toRead });
      if (bytesRead <= 0) {
        throw new Error(`No se pudo leer el archivo completo para SHA-256 (${offset}/${fileSize})`);
      }
      const slice: Uint8Array = new Uint8Array(rawBuf, 0, bytesRead);
      await md.update({ data: slice });
      offset += bytesRead;
    }

    const digest: cryptoFramework.DataBlob = await md.digest();
    return E2eeCrypto.bytesToHex(digest.data);
  }
}
