// Bundles the summary/note renderer for the iPad app into ../ReOS/Web.
// It imports the Mac app's own markdown helpers, so both render alike.
import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vite';

const here = (p: string) => fileURLToPath(new URL(p, import.meta.url));

export default defineConfig({
	configFile: false,
	root: here('.'),
	base: './',
	resolve: { alias: { $lib: here('../../src/lib') } },
	// WebKit won't run module or crossorigin scripts from the app's reos:// scheme.
	plugins: [
		{
			name: 'classic-script',
			enforce: 'post',
			transformIndexHtml: {
				order: 'post',
				handler: (html) => html.replace(/type="module" crossorigin/g, 'defer').replace(/ crossorigin/g, '')
			}
		}
	],
	build: {
		outDir: here('../ReOS/Web'),
		emptyOutDir: true,
		assetsInlineLimit: 0,
		modulePreload: false,
		rollupOptions: { output: { format: 'iife' } }
	}
});
