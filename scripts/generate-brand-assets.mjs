import sharp from 'sharp';
import { mkdir, readFile } from 'node:fs/promises';
await mkdir('assets', { recursive: true });
const icon = await readFile('assets/icon.svg');
const splash = await readFile('assets/splash.svg');
await sharp(icon).resize(1024, 1024).png().toFile('assets/icon.png');
await sharp(splash).resize(2732, 2732, { fit: 'contain', background: '#070612' }).png().toFile('assets/splash.png');
console.log('Generated OmniHub icon and splash PNGs.');
