import { build } from 'esbuild'

await build({
  entryPoints: ['main.mjs'],
  bundle: true,
  platform: 'node',
  format: 'cjs',
  target: 'node24',
  minify: true,
  legalComments: 'external',
  outfile: 'dist/index.cjs'
})
