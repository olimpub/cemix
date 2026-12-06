'use strict';

var PdfPrinter = require('pdfmake');
var vfsData = require('pdfmake/build/vfs_fonts.js');
var vfs = vfsData && vfsData.pdfMake && vfsData.pdfMake.vfs ? vfsData.pdfMake.vfs : vfsData;

var fonts = {
  Roboto: {
    normal: Buffer.from(vfs['Roboto-Regular.ttf'], 'base64'),
    bold: Buffer.from(vfs['Roboto-Medium.ttf'], 'base64'),
    italics: Buffer.from(vfs['Roboto-Italic.ttf'], 'base64'),
    bolditalics: Buffer.from(vfs['Roboto-MediumItalic.ttf'], 'base64')
  }
};

var printer = new PdfPrinter(fonts);

// Official Cemix vector wordmark (exact paths from cemix.hu, brand color #056BA7)
var CEMIX_LOGO_SVG =
  '<svg width="496" height="129" viewBox="0 0 496 129" xmlns="http://www.w3.org/2000/svg">' +
  '<path d="M94.82 57.94L101.63 14.13C94.11 11.28 84.35 9.64001 73.99 9.64001C40.66 9.64001 9.72 36.36 3.41 70C-2 102.89 19.03 128.28 52.07 128.28C62.88 128.28 75.64 126.17 82.56 123.78L84.7 123.07L91.27 80.82C81.5 88.78 74.29 91.49 65.89 91.49C52.37 91.49 44.1 81.43 46.21 68.66C48.31 56.5 60.03 46.74 72.95 46.74C80.91 46.74 86.88 50 94.83 57.95" fill="#056BA7"/>' +
  '<path d="M150.18 99.41C147.84 104.27 145.34 106.4 141.4 106.4C135.64 106.41 133.91 102.48 135.07 92.32L188.32 92.19C190.54 84.93 189.81 73.99 187.5 67.02C181.7 50.67 169.68 42.96 150.15 43.01C124.58 43.07 103.27 60.86 99.32 86.49C95.65 111.81 111.15 128.91 138.4 128.84C152.31 128.81 164.07 124.53 174.36 115.1C180.07 109.8 182.7 106.59 186.14 99.31L150.17 99.4L150.18 99.41ZM137.85 75.19C139.46 68.51 142.94 65.02 147.86 65.01C153.06 65 155.63 68.47 155.42 75.15L137.86 75.2L137.85 75.19Z" fill="#056BA7"/>' +
  '<path d="M204.75 44.6L240.55 44.51L238.37 58.17C243.91 47.55 252.99 42.37 263.71 42.34C274.44 42.32 280.15 47.46 283.61 60.03C292.17 46.82 299.22 42.25 310.24 42.23C326.62 42.19 335.45 54.44 332.6 72.65L324.13 125.89H287.32L294.57 80.78C295.24 76.23 293.47 73.35 290.42 73.36C287.08 73.36 284.08 76.56 283.54 80.8L276.31 125.89H239.8L247 79.83C247.54 75.88 245.91 73.46 242.87 73.47C238.82 73.48 236.53 76.37 235.58 82.28L228.64 125.89H191.84L204.73 44.6H204.75Z" fill="#056BA7"/>' +
  '<path d="M392.75 19.24C390.89 30.77 381.73 38.21 369.65 38.24C357.15 38.27 349.83 30.87 351.7 19.34C353.57 7.81999 362.72 0.0599945 374.51 0.0299945C387.58 -5.53578e-06 394.62 7.70999 392.75 19.24ZM349.98 44.65L387.05 44.56L374.41 125.89H337.35L349.97 44.65H349.98Z" fill="#056BA7"/>' +
  '<path d="M495.09 44.55C481.27 44.55 467.45 44.55 453.63 44.55L442.3 62.18L437.66 44.54C423.5 44.54 409.34 44.54 395.18 44.54L419.2 83.3L382.55 125.89H425.03L436.37 108.24L441.01 125.89H482.44L461.93 83.2L495.08 44.56L495.09 44.55Z" fill="#056BA7"/>' +
  '</svg>';

var LABELS = {
  HU: {
    defaultTitle: 'CSOMAGKÍSÉRŐ DOKUMENTUM',
    subtitle: 'CEMIX Hungary Kft.',
    deliveryNo: 'Szállítólevél száma(i):',
    transportNo: 'Fuvar száma:',
    issueDate: 'Kiállítás dátuma:',
    buyerHeader: 'VEVŐ (MEGRENDELŐ)',
    consigneeHeader: 'ÁRUFOGADÓ / LERAKÓHELY',
    totalPallets: 'ÖSSZES RAKLAP',
    fullPallets: 'EGÉSZ RAKLAP',
    mixedPallets: 'VEGYES RAKLAP',
    totalWeight: 'ÖSSZSÚLY',
    fullSectionTitle: 'BONTATLAN GYÁRI EGÉSZ RAKLAPOK',
    fullSectionWeight: 'Egész raklapok súlya: ',
    mixedSectionPrefix: 'VEGYES RAKLAP: ',
    mixedPalletWeight: 'Raklap súlya: ',
    colLine: '#',
    colCode: 'Cikkszám',
    colDesc: 'Megnevezés / EAN',
    colFullPallets: 'Egész raklap',
    colQty: 'Mennyiség',
    colWeight: 'Súly',
    defaultFooter: 'A csomagkísérő dokumentum a raklapokra csomagolt áruk beazonosítását segíti, nem áruátvételi dokumentum.',
    pageWord: 'Oldal'
  },
  EN: {
    defaultTitle: 'PACKING LIST',
    subtitle: 'CEMIX Hungary Kft.',
    deliveryNo: 'Delivery Note No.:',
    transportNo: 'Transport No.:',
    issueDate: 'Issue Date:',
    buyerHeader: 'SOLD-TO PARTY / BUYER',
    consigneeHeader: 'CONSIGNEE / DELIVERY ADDRESS',
    totalPallets: 'TOTAL PALLETS',
    fullPallets: 'FULL PALLETS',
    mixedPallets: 'MIXED PALLETS',
    totalWeight: 'TOTAL WEIGHT',
    fullSectionTitle: 'FULL FACTORY PALLETS',
    fullSectionWeight: 'Full Pallets Weight: ',
    mixedSectionPrefix: 'MIXED PALLET: ',
    mixedPalletWeight: 'Pallet Weight: ',
    colLine: '#',
    colCode: 'Item Code',
    colDesc: 'Description / EAN',
    colFullPallets: 'Full Pallets',
    colQty: 'Quantity',
    colWeight: 'Weight',
    defaultFooter: 'This packing list assists in identifying palletized goods and does not serve as a formal proof of delivery.',
    pageWord: 'Page'
  }
};

function safeStr(val, fallback) {
  if (val === null || val === undefined) return fallback || '';
  var s = String(val).trim();
  return s.length > 0 ? s : (fallback || '');
}

function resolveLanguage(templateId, data) {
  var tid = safeStr(templateId).toUpperCase();
  var lang = safeStr(data && data.language).toUpperCase();
  var country = safeStr(data && data.consigneeCountry).toUpperCase();

  if (tid === 'EN' || tid.indexOf('_EN') !== -1 || lang === 'EN') {
    return 'EN';
  }
  if (tid === 'HU' || lang === 'HU') {
    return 'HU';
  }
  if (country && country !== 'HU') {
    return 'EN';
  }
  return 'HU';
}

function buildItemDescriptionStack(item) {
  var name = safeStr(item.itemName);
  var ean = safeStr(item.ean);
  if (!name && item.itemNameWithEan) {
    return { text: safeStr(item.itemNameWithEan), fontSize: 9, color: '#111827' };
  }
  var stack = [{ text: name, fontSize: 9, bold: true, color: '#111827' }];
  if (ean) {
    stack.push({ text: 'EAN: ' + ean, fontSize: 8, color: '#4B5563', margin: [0, 2, 0, 0] });
  }
  return { stack: stack };
}

function gridLayout(headerFill) {
  return {
    hLineWidth: function (i, node) {
      if (i === 0 || i === 1 || i === node.table.body.length) return 0.8;
      return 0.4;
    },
    vLineWidth: function (i, node) {
      if (i === 0 || i === node.table.widths.length) return 0.8;
      return 0.4;
    },
    hLineColor: function (i) {
      return i <= 1 ? '#374151' : '#CBD5E1';
    },
    vLineColor: function () {
      return '#CBD5E1';
    },
    fillColor: function (rowIndex) {
      if (rowIndex === 0) return headerFill || '#E5E7EB';
      return rowIndex % 2 === 0 ? '#F9FAFB' : null;
    },
    paddingLeft: function () { return 6; },
    paddingRight: function () { return 6; },
    paddingTop: function () { return 5; },
    paddingBottom: function () { return 5; }
  };
}

function buildDocDefinition(payload) {
  var templateObj = (payload && payload.template) ? payload.template : {};
  var data = templateObj.data || payload || {};
  var lang = resolveLanguage(templateObj.id, data);
  var L = LABELS[lang];

  var title = safeStr(data.title, L.defaultTitle);
  var footerNote = safeStr(data.footerNote, L.defaultFooter);
  var deliveryNo = safeStr(data.deliveryNo, '-');
  var transportNo = safeStr(data.transportNo, '-');
  var issueDate = safeStr(data.issueDate, '-');
  var buyerName = safeStr(data.buyerName, safeStr(data.buyer, '-'));
  var buyerAddress = safeStr(data.buyerAddress, '');
  var consigneeName = safeStr(data.consigneeName, safeStr(data.consignee, '-'));
  var consigneeAddress = safeStr(data.consigneeAddress, '');

  var fullPalletItems = Array.isArray(data.fullPalletItems) ? data.fullPalletItems : [];
  var mixedPallets = Array.isArray(data.pallets) ? data.pallets : [];

  var hasFull = fullPalletItems.length > 0;
  var hasMixed = mixedPallets.length > 0;

  var totalPalletDisplay = safeStr(data.totalPalletDisplay, String(data.totalPalletCount || 0));
  var fullPalletDisplay = safeStr(data.fullPalletDisplay, String(data.fullPalletCount || 0));
  var mixedPalletDisplay = safeStr(data.mixedPalletDisplay, String(data.mixedPalletCount || 0));
  var totalWeightDisplay = safeStr(data.totalDeliveryWeightDisplay, '0 KG');
  var palletSummaryText = safeStr(data.palletSummaryText, '');

  var content = [];

  // 1. TOP DOCUMENT HEADER
  content.push({
    columns: [
      {
        width: '*',
        stack: [
          { svg: CEMIX_LOGO_SVG, width: 112, margin: [0, 0, 0, 5] },
          { text: title, fontSize: 16.5, bold: true, color: '#111827', margin: [0, 0, 0, 0] }
        ]
      },
      {
        width: 235,
        table: {
          widths: [98, '*'],
          body: [
            [
              { text: L.deliveryNo, fontSize: 8.5, color: '#374151', bold: true },
              { text: deliveryNo, fontSize: 9.5, color: '#111827', bold: true }
            ],
            [
              { text: L.transportNo, fontSize: 8.5, color: '#374151', bold: true },
              { text: transportNo, fontSize: 9, color: '#111827' }
            ],
            [
              { text: L.issueDate, fontSize: 8.5, color: '#374151', bold: true },
              { text: issueDate, fontSize: 9, color: '#111827' }
            ]
          ]
        },
        layout: {
          hLineWidth: function (i, node) { return (i === 0 || i === node.table.body.length) ? 0.8 : 0.4; },
          vLineWidth: function (i, node) { return (i === 0 || i === node.table.widths.length) ? 0.8 : 0; },
          hLineColor: function () { return '#9CA3AF'; },
          vLineColor: function () { return '#9CA3AF'; },
          fillColor: function () { return '#F9FAFB'; },
          paddingLeft: function () { return 6; },
          paddingRight: function () { return 6; },
          paddingTop: function () { return 3.5; },
          paddingBottom: function () { return 3.5; }
        }
      }
    ],
    margin: [0, 0, 0, 10]
  });

  // 2. BUYER & CONSIGNEE TWO-COLUMN BOX
  content.push({
    table: {
      widths: ['50%', '50%'],
      body: [
        [
          { text: L.buyerHeader, fontSize: 8, bold: true, color: '#374151', fillColor: '#E5E7EB' },
          { text: L.consigneeHeader, fontSize: 8, bold: true, color: '#374151', fillColor: '#E5E7EB' }
        ],
        [
          {
            stack: [
              { text: buyerName, fontSize: 10, bold: true, color: '#111827' },
              buyerAddress ? { text: buyerAddress, fontSize: 8.5, color: '#374151', margin: [0, 2, 0, 0] } : { text: '' }
            ]
          },
          {
            stack: [
              { text: consigneeName, fontSize: 10, bold: true, color: '#111827' },
              consigneeAddress ? { text: consigneeAddress, fontSize: 8.5, color: '#374151', margin: [0, 2, 0, 0] } : { text: '' }
            ]
          }
        ]
      ]
    },
    layout: {
      hLineWidth: function () { return 0.8; },
      vLineWidth: function () { return 0.8; },
      hLineColor: function () { return '#9CA3AF'; },
      vLineColor: function () { return '#9CA3AF'; },
      paddingLeft: function () { return 7; },
      paddingRight: function () { return 7; },
      paddingTop: function () { return 4; },
      paddingBottom: function () { return 5; }
    },
    margin: [0, 0, 0, 10]
  });

  // 3. PALLET & WEIGHT SUMMARY BANNER
  var summaryBody = [
    [
      {
        stack: [
          { text: L.totalPallets, fontSize: 7.5, bold: true, color: '#4B5563', alignment: 'center' },
          { text: totalPalletDisplay, fontSize: 13, bold: true, color: '#111827', alignment: 'center', margin: [0, 2, 0, 0] }
        ]
      },
      {
        stack: [
          { text: L.fullPallets, fontSize: 7.5, bold: true, color: '#4B5563', alignment: 'center' },
          { text: fullPalletDisplay, fontSize: 13, bold: true, color: '#111827', alignment: 'center', margin: [0, 2, 0, 0] }
        ]
      },
      {
        stack: [
          { text: L.mixedPallets, fontSize: 7.5, bold: true, color: '#4B5563', alignment: 'center' },
          { text: mixedPalletDisplay, fontSize: 13, bold: true, color: '#111827', alignment: 'center', margin: [0, 2, 0, 0] }
        ]
      },
      {
        stack: [
          { text: L.totalWeight, fontSize: 7.5, bold: true, color: '#4B5563', alignment: 'center' },
          { text: totalWeightDisplay, fontSize: 13, bold: true, color: '#111827', alignment: 'center', margin: [0, 2, 0, 0] }
        ]
      }
    ]
  ];

  if (palletSummaryText) {
    summaryBody.push([
      {
        text: palletSummaryText,
        colSpan: 4,
        fontSize: 9,
        bold: true,
        color: '#1F2937',
        alignment: 'center',
        fillColor: '#E5E7EB'
      },
      {}, {}, {}
    ]);
  }

  content.push({
    table: {
      widths: ['25%', '25%', '25%', '25%'],
      body: summaryBody
    },
    layout: {
      hLineWidth: function (i, node) { return (i === 0 || i === node.table.body.length) ? 1 : 0.6; },
      vLineWidth: function (i, node) { return (i === 0 || i === node.table.widths.length) ? 1 : 0.6; },
      hLineColor: function () { return '#374151'; },
      vLineColor: function () { return '#9CA3AF'; },
      fillColor: function (rowIndex) { return rowIndex === 0 ? '#F3F4F6' : '#E5E7EB'; },
      paddingLeft: function () { return 6; },
      paddingRight: function () { return 6; },
      paddingTop: function () { return 5; },
      paddingBottom: function () { return 5; }
    },
    margin: [0, 0, 0, 14]
  });

  // 4. SECTION A — FULL FACTORY PALLETS
  if (hasFull) {
    var fullHeaderBanner = {
      table: {
        widths: ['*', 'auto'],
        body: [[
          { text: L.fullSectionTitle, fontSize: 10, bold: true, color: '#FFFFFF' },
          { text: L.fullSectionWeight + safeStr(data.fullPalletsTotalWeightDisplay, ''), fontSize: 9.5, bold: true, color: '#FFFFFF', alignment: 'right' }
        ]]
      },
      layout: {
        hLineWidth: function () { return 0; },
        vLineWidth: function () { return 0; },
        fillColor: function () { return '#374151'; },
        paddingLeft: function () { return 8; },
        paddingRight: function () { return 8; },
        paddingTop: function () { return 5; },
        paddingBottom: function () { return 5; }
      }
    };

    var fullTableBody = [[
      { text: L.colLine, fontSize: 8.5, bold: true, color: '#111827', alignment: 'center' },
      { text: L.colCode, fontSize: 8.5, bold: true, color: '#111827' },
      { text: L.colDesc, fontSize: 8.5, bold: true, color: '#111827' },
      { text: L.colFullPallets, fontSize: 8.5, bold: true, color: '#111827', alignment: 'center' },
      { text: L.colQty, fontSize: 8.5, bold: true, color: '#111827', alignment: 'right' },
      { text: L.colWeight, fontSize: 8.5, bold: true, color: '#111827', alignment: 'right' }
    ]];

    for (var fi = 0; fi < fullPalletItems.length; fi++) {
      var fItem = fullPalletItems[fi] || {};
      var palletStack = [{ text: safeStr(fItem.palletCountDisplay, String(fItem.palletCount || '')), fontSize: 9.5, bold: true, alignment: 'center', color: '#111827' }];
      if (fItem.palletSizeDisplay) {
        palletStack.push({ text: '(' + safeStr(fItem.palletSizeDisplay) + ')', fontSize: 7.5, alignment: 'center', color: '#4B5563', margin: [0, 1, 0, 0] });
      }
      fullTableBody.push([
        { text: String(fItem.lineNo || (fi + 1)), fontSize: 8.5, alignment: 'center', color: '#374151' },
        { text: safeStr(fItem.itemCode), fontSize: 9, bold: true, color: '#111827' },
        buildItemDescriptionStack(fItem),
        { stack: palletStack },
        { text: safeStr(fItem.qtyDisplay), fontSize: 9, bold: true, alignment: 'right', color: '#111827' },
        { text: safeStr(fItem.weightDisplay), fontSize: 9, alignment: 'right', color: '#111827' }
      ]);
    }

    content.push({
      stack: [
        fullHeaderBanner,
        {
          table: {
            headerRows: 1,
            widths: [20, 78, '*', 82, 58, 58],
            body: fullTableBody
          },
          layout: gridLayout('#E5E7EB')
        }
      ],
      margin: [0, 0, 0, 14]
    });
  }

  // 5. SECTION B — MIXED PALLETS (#01, #02, ...)
  if (hasMixed) {
    for (var pi = 0; pi < mixedPallets.length; pi++) {
      var pal = mixedPallets[pi] || {};
      var palItems = Array.isArray(pal.items) ? pal.items : [];
      var palTitle = L.mixedSectionPrefix + safeStr(pal.palletDisplayName, safeStr(pal.palletCode, '#' + (pi + 1)));

      var palBanner = {
        table: {
          widths: ['*', 'auto'],
          body: [[
            { text: palTitle, fontSize: 10.5, bold: true, color: '#FFFFFF' },
            { text: L.mixedPalletWeight + safeStr(pal.totalWeightDisplay, '0 KG'), fontSize: 9.5, bold: true, color: '#FFFFFF', alignment: 'right' }
          ]]
        },
        layout: {
          hLineWidth: function () { return 0; },
          vLineWidth: function () { return 0; },
          fillColor: function () { return '#111827'; },
          paddingLeft: function () { return 8; },
          paddingRight: function () { return 8; },
          paddingTop: function () { return 5; },
          paddingBottom: function () { return 5; }
        }
      };

      var palTableBody = [[
        { text: L.colLine, fontSize: 8.5, bold: true, color: '#111827', alignment: 'center' },
        { text: L.colCode, fontSize: 8.5, bold: true, color: '#111827' },
        { text: L.colDesc, fontSize: 8.5, bold: true, color: '#111827' },
        { text: L.colQty, fontSize: 8.5, bold: true, color: '#111827', alignment: 'right' },
        { text: L.colWeight, fontSize: 8.5, bold: true, color: '#111827', alignment: 'right' }
      ]];

      for (var ii = 0; ii < palItems.length; ii++) {
        var mItem = palItems[ii] || {};
        palTableBody.push([
          { text: String(mItem.lineNo || (ii + 1)), fontSize: 8.5, alignment: 'center', color: '#374151' },
          { text: safeStr(mItem.itemCode), fontSize: 9, bold: true, color: '#111827' },
          buildItemDescriptionStack(mItem),
          { text: safeStr(mItem.qtyDisplay), fontSize: 9.5, bold: true, alignment: 'right', color: '#111827' },
          { text: safeStr(mItem.weightDisplay), fontSize: 9, alignment: 'right', color: '#111827' }
        ]);
      }

      content.push({
        unbreakable: palItems.length <= 12,
        stack: [
          palBanner,
          {
            table: {
              headerRows: 1,
              widths: [20, 82, '*', 68, 62],
              body: palTableBody
            },
            layout: gridLayout('#E5E7EB')
          }
        ],
        margin: [0, 0, 0, 12]
      });
    }
  }

  return {
    pageSize: 'A4',
    pageOrientation: 'portrait',
    pageMargins: [32, 32, 32, 46],
    defaultStyle: {
      font: 'Roboto',
      fontSize: 9,
      color: '#111827'
    },
    content: content,
    footer: function (currentPage, pageCount) {
      return {
        margin: [32, 8, 32, 0],
        stack: [
          {
            canvas: [
              { type: 'line', x1: 0, y1: 0, x2: 531, y2: 0, lineWidth: 0.5, lineColor: '#9CA3AF' }
            ],
            margin: [0, 0, 0, 5]
          },
          {
            columns: [
              { text: footerNote, width: '*', fontSize: 7.5, italics: true, color: '#4B5563' },
              {
                text: L.pageWord + ': ' + currentPage + ' / ' + pageCount,
                width: 80,
                fontSize: 8,
                bold: true,
                alignment: 'right',
                color: '#374151'
              }
            ]
          }
        ]
      };
    }
  };
}

function generatePackingListPdfBuffer(payload) {
  return new Promise(function (resolve, reject) {
    try {
      var docDefinition = buildDocDefinition(payload || {});
      var pdfDoc = printer.createPdfKitDocument(docDefinition);
      var chunks = [];
      pdfDoc.on('data', function (chunk) {
        chunks.push(chunk);
      });
      pdfDoc.on('end', function () {
        resolve(Buffer.concat(chunks));
      });
      pdfDoc.on('error', function (err) {
        reject(err);
      });
      pdfDoc.end();
    } catch (err) {
      reject(err);
    }
  });
}

module.exports = {
  generatePackingListPdfBuffer: generatePackingListPdfBuffer,
  buildDocDefinition: buildDocDefinition
};
