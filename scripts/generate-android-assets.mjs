import sharp from 'sharp';
import { mkdir, readFile } from 'node:fs/promises';
import path from 'node:path';

const root = 'android/app/src/main/res';
const icon = await readFile('assets/icon.svg');
const splash = await readFile('assets/splash.svg');

// Keep the source artwork available for release review.
await mkdir('assets', { recursive: true });
await sharp(icon).resize(1024, 1024).png().toFile('assets/icon.png');
await sharp(splash).resize(1080, 1920, { fit: 'contain', background: '#070612' }).png().toFile('assets/splash.png');

// Generate launcher resources directly with Sharp. This avoids the
// @capacitor/assets HTML parser dependency chain in the build environment.
const densities = {
  mdpi: 48,
  hdpi: 72,
  xhdpi: 96,
  xxhdpi: 144,
  xxxhdpi: 192,
};
for (const [density, size] of Object.entries(densities)) {
  const dir = path.join(root, `mipmap-${density}`);
  await mkdir(dir, { recursive: true });
  for (const name of ['ic_launcher', 'ic_launcher_round']) {
    await sharp(icon).resize(size, size, { fit: 'cover' }).png().toFile(path.join(dir, `${name}.png`));
  }
}

const adaptiveDir = path.join(root, 'mipmap-anydpi-v26');
await mkdir(adaptiveDir, { recursive: true });
const foreground = path.join(root, 'drawable');
await mkdir(foreground, { recursive: true });
await sharp(icon).resize(432, 432, { fit: 'contain' }).png().toFile(path.join(foreground, 'ic_launcher_foreground.png'));
const adaptive = `<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background" />
    <foreground android:drawable="@drawable/ic_launcher_foreground" />
</adaptive-icon>
`;
await import('node:fs/promises').then(({ writeFile }) => Promise.all([
  writeFile(path.join(adaptiveDir, 'ic_launcher.xml'), adaptive),
  writeFile(path.join(adaptiveDir, 'ic_launcher_round.xml'), adaptive),
]));
const valuesDir = path.join(root, 'values');
await mkdir(valuesDir, { recursive: true });
const colorsPath = path.join(valuesDir, 'ic_launcher_background.xml');
const colors = `<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">#070612</color>
</resources>
`;
await import('node:fs/promises').then(({ writeFile }) => writeFile(colorsPath, colors));
console.log('Generated OmniHub Android launcher resources without @capacitor/assets.');
