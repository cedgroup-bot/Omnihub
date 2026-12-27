import sharp from 'sharp';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';

const root = 'android/app/src/main/res';
const icon = await readFile('assets/icon.svg');
const splash = await readFile('assets/splash.svg');

await mkdir('assets', { recursive: true });
await sharp(icon).resize(1024, 1024).png().toFile('assets/icon.png');
await sharp(splash).resize(1080, 1920, { fit: 'cover' }).png().toFile('assets/splash.png');

// Standard Android launcher icons at every density.
const densities = { mdpi: 48, hdpi: 72, xhdpi: 96, xxhdpi: 144, xxxhdpi: 192 };
for (const [density, size] of Object.entries(densities)) {
  const dir = path.join(root, `mipmap-${density}`);
  await mkdir(dir, { recursive: true });
  for (const name of ['ic_launcher', 'ic_launcher_round']) {
    await sharp(icon).resize(size, size).png().toFile(path.join(dir, `${name}.png`));
  }
}

// Adaptive icons use a safe inset so Android's circle/squircle masks never clip the mark.
const adaptiveDir = path.join(root, 'mipmap-anydpi-v26');
await mkdir(adaptiveDir, { recursive: true });
const drawable = path.join(root, 'drawable');
await mkdir(drawable, { recursive: true });
await sharp(icon).resize(432, 432, { fit: 'contain' }).png().toFile(path.join(drawable, 'ic_launcher_foreground.png'));
const adaptive = `<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@color/ic_launcher_background" />
    <foreground android:drawable="@drawable/ic_launcher_foreground" />
</adaptive-icon>
`;
await Promise.all([
  writeFile(path.join(adaptiveDir, 'ic_launcher.xml'), adaptive),
  writeFile(path.join(adaptiveDir, 'ic_launcher_round.xml'), adaptive),
]);
const valuesDir = path.join(root, 'values');
await mkdir(valuesDir, { recursive: true });
await writeFile(path.join(valuesDir, 'omnihub_splash_background.xml'), `<?xml version="1.0" encoding="utf-8"?>\n<resources><color name="omnihub_splash_background">#080e1a</color></resources>`);
await writeFile(path.join(valuesDir, 'ic_launcher_background.xml'), `<?xml version="1.0" encoding="utf-8"?>
<resources><color name="ic_launcher_background">#101529</color></resources>`);

// Native Android cold-start splash: portrait and landscape resources plus a
// launch_background drawable consumed by Capacitor's launch theme.
await sharp(splash).resize(1080, 1920, { fit: 'cover' }).png().toFile(path.join(drawable, 'splash.png'));
const landscapeDir = path.join(root, 'drawable-land');
await mkdir(landscapeDir, { recursive: true });
await sharp(splash).resize(1920, 1080, { fit: 'contain', background: '#080e1a' }).png().toFile(path.join(landscapeDir, 'splash.png'));
await writeFile(path.join(drawable, 'launch_background.xml'), `<?xml version="1.0" encoding="utf-8"?>
<layer-list xmlns:android="http://schemas.android.com/apk/res/android">
    <item android:drawable="@color/omnihub_splash_background" />
    <item><bitmap android:src="@drawable/splash" android:gravity="fill" /></item>
</layer-list>`);
console.log('Generated OmniHub web, launcher, adaptive icon, and native Android splash assets.');
