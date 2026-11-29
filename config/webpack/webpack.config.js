const { generateWebpackConfig, merge } = require('shakapacker')
const BundleAnalyzerPlugin = require('webpack-bundle-analyzer').BundleAnalyzerPlugin
const { VueLoaderPlugin } = require('vue-loader')
const fs = require('fs')
const path = require('path')
const zlib = require('zlib')

// StevensED: pdf.js worker, standard fonts, CMaps and wasm decoders are served from
// /packs/pdfjs-<version>/ (bundled locally, no CDN). See app/javascript/lib/stevensed_pdf.js.
class CopyPdfjsAssetsPlugin {
  apply (compiler) {
    compiler.hooks.afterEmit.tap('CopyPdfjsAssetsPlugin', () => {
      const root = path.dirname(require.resolve('pdfjs-dist/package.json'))
      const { version } = require('pdfjs-dist/package.json')
      const target = path.join(compiler.options.output.path, `pdfjs-${version}`)

      fs.mkdirSync(target, { recursive: true })
      const worker = fs.readFileSync(path.join(root, 'legacy/build/pdf.worker.min.mjs'))
      const workerPath = path.join(target, 'pdf.worker.min.mjs')

      fs.writeFileSync(workerPath, worker)
      fs.writeFileSync(`${workerPath}.gz`, zlib.gzipSync(worker, { level: 9 }))
      fs.writeFileSync(`${workerPath}.br`, zlib.brotliCompressSync(worker))

      for (const dir of ['standard_fonts', 'cmaps', 'wasm']) {
        fs.cpSync(path.join(root, dir), path.join(target, dir), { recursive: true })
      }
    })
  }
}

const configs = generateWebpackConfig({
  resolve: {
    extensions: ['.css', '.scss', '.vue']
  },
  performance: {
    maxEntrypointSize: 0
  },
  optimization: {
    runtimeChunk: false,
    concatenateModules: !process.env.BUNDLE_ANALYZE,
    splitChunks: {
      chunks (chunk) {
        return chunk.name !== 'rollbar' && chunk.name !== 'dynamic-editor'
      },
      cacheGroups: {
        default: false,
        applicationVendors: {
          test: /\/node_modules\//,
          chunks: chunk => chunk.name === 'application'
        },
        drawVendors: {
          test: /\/node_modules\//,
          chunks: chunk => chunk.name === 'draw'
        },
        formVendors: {
          test: /\/node_modules\//,
          chunks: chunk => chunk.name === 'form'
        }
      }
    }
  },
  plugins: [
    process.env.BUNDLE_ANALYZE && new BundleAnalyzerPlugin(),
    new VueLoaderPlugin(),
    new CopyPdfjsAssetsPlugin()
  ].filter(Boolean)
})

configs.module.rules[3].exclude = /dynamic_styles\.scss$/

configs.module = merge({
  rules: [
    {
      test: /dynamic_styles\.scss$/,
      use: ['css-loader', 'postcss-loader', 'sass-loader']
    },
    {
      test: /@hotwired\/turbo\/dist/,
      loader: 'string-replace-loader',
      options: {
        search: 'const PREFETCH_DELAY = 100;',
        replace: 'const PREFETCH_DELAY = 0;'
      }
    },
    {
      test: /\.vue$/,
      use: [{
        loader: 'vue-loader',
        options: {
          compilerOptions: {
            isCustomElement: tag => tag.includes('-')
          }
        }
      }]
    }
  ]
}, configs.module)

module.exports = configs
