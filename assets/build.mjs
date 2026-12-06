import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { transform } from 'esbuild';

const viewer = new URL('../priv/viewer/', import.meta.url);
const dist = new URL('dist/', viewer);
const checking = process.argv.includes('--check');

const assets = await Promise.all(['css', 'js'].map(async (loader) => {
  const name = `app.${loader}`;
  const source = await readFile(new URL(name, viewer), 'utf8');
  const { code, warnings } = await transform(source, {
    charset: 'utf8',
    loader,
    minify: true,
    sourcefile: name,
  });

  for (const warning of warnings) console.warn(`${name}: ${warning.text}`);
  return { name, code };
}));

if (!checking) await mkdir(dist, { recursive: true });

for (const { name, code } of assets) {
  const output = new URL(name, dist);
  if (checking) {
    const saved = await readFile(output, 'utf8').catch((error) => {
      if (error.code !== 'ENOENT') throw error;
    });

    if (saved !== code) {
      console.error(`priv/viewer/dist/${name} is stale. Run npm --prefix assets run build.`);
      process.exitCode = 1;
    }
  } else {
    await writeFile(output, code);
  }
}
