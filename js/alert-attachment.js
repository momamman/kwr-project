/* ================================================================================
   MODULE: ALERT ATTACHMENT — builds a JPEG copy of the invoice for Return Alerts.

   The alert tab currently opens wa.me / sms: / mailto: deep links, which cannot
   carry a file. This module renders the same A4 invoice sheet used by the print
   dialog to a JPEG with html2canvas and hands that file to the system share sheet
   (navigator.share with files), so the recipient receives the actual invoice
   copy alongside the reminder text.

   If the device/browser cannot share files, the caller falls back to downloading
   the JPEG and opening the channel, where the user can attach it manually.

   The invoice is never rebuilt from the alert text: it uses the same
   buildInvoicePrintView()/printSheetMarkup() as the print dialog, so the copy
   matches what would be printed for that invoice.
   ============================================================================== */

const ALERT_INVOICE_CDN = 'https://cdn.jsdelivr.net/npm/html2canvas@1.4.1/dist/html2canvas.min.js';
const ALERT_INVOICE_SRI = 'sha384-ZZ1pncU3bQe8y31yfZdMFdSpttDoPmOZg2wguVK9almUodir1PghgT0eY7Mrty8H';

let alertHtml2canvasLoader = null;

function alertLoadHtml2canvas() {
  if (typeof window.html2canvas === 'function') return Promise.resolve(window.html2canvas);
  if (alertHtml2canvasLoader) return alertHtml2canvasLoader;

  alertHtml2canvasLoader = new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = ALERT_INVOICE_CDN;
    script.integrity = ALERT_INVOICE_SRI;
    script.crossOrigin = 'anonymous';
    script.async = true;
    script.onload = () => {
      if (typeof window.html2canvas === 'function') resolve(window.html2canvas);
      else reject(new Error('The invoice-image library loaded but is unavailable.'));
    };
    script.onerror = () => {
      alertHtml2canvasLoader = null;
      reject(new Error('Could not load the invoice-image library (html2canvas). Check your connection and try again.'));
    };
    document.head.appendChild(script);
  });

  return alertHtml2canvasLoader;
}

function alertWaitForMedia(root) {
  const images = Array.from(root.querySelectorAll('img'));
  return Promise.all(images.map(img => {
    if (img.complete) return Promise.resolve();
    return new Promise(resolve => {
      img.addEventListener('load', resolve, { once: true });
      img.addEventListener('error', resolve, { once: true });
    });
  })).then(() => (document.fonts ? document.fonts.ready : Promise.resolve()));
}

/**
 * Render an invoice to a JPEG File using the print sheet markup.
 * Returns { file, blob, canvas, view } or throws; the caller must not send
 * the alert if this fails.
 */
async function buildInvoiceJpeg(inv, options = {}) {
  if (!inv || !inv.invoiceNo) throw new Error('The invoice has no number, so a copy cannot be created.');
  if (typeof buildInvoicePrintView !== 'function') throw new Error('The invoice renderer is not available.');
  if (typeof printSheetMarkup !== 'function') throw new Error('The invoice markup is not available.');

  const html2canvas = await alertLoadHtml2canvas();
  const view = buildInvoicePrintView(inv);
  if (!view || !view.number) throw new Error('The invoice could not be rendered for the copy.');

  // Emulate the A4 page (210 x 297 mm) with the same 14/12/15 mm page inset
  // used by the print stylesheet, so the attachment looks like the printout.
  const page = document.createElement('div');
  page.className = 'alert-invoice-capture-page';
  page.setAttribute('aria-hidden', 'true');
  page.style.cssText = 'position:fixed;left:-10000px;top:0;width:210mm;padding:14mm 12mm 15mm;background:#ffffff;box-sizing:border-box;display:block;';

  const sheet = document.createElement('div');
  sheet.className = 'print-sheet';
  sheet.style.display = 'block';
  sheet.innerHTML = printSheetMarkup(view);
  page.appendChild(sheet);

  const hadPrintDocument = document.body.classList.contains('print-document');
  document.body.classList.add('print-document');
  document.body.appendChild(page);

  try {
    await alertWaitForMedia(page);
    if (typeof applyPrintPageFill === 'function') applyPrintPageFill(sheet);

    const canvas = await html2canvas(page, {
      backgroundColor: '#ffffff',
      scale: options.scale || 2,
      useCORS: true,
      logging: false,
      windowWidth: Math.max(page.scrollWidth, 1200)
    });

    if (!canvas || !canvas.width || !canvas.height) throw new Error('The invoice image was empty.');

    const blob = await new Promise(resolve => canvas.toBlob(resolve, 'image/jpeg', 0.92));
    if (!blob) throw new Error('The invoice image could not be encoded.');

    const safe = String(view.number)
      .replace(/[^a-z0-9]+/gi, '-')
      .replace(/^-+|-+$/g, '')
      .toLowerCase() || 'invoice';
    const file = new File([blob], `invoice-${safe}.jpg`, { type: 'image/jpeg' });
    return { file, blob, canvas, view };
  } finally {
    page.remove();
    if (!hadPrintDocument) document.body.classList.remove('print-document');
  }
}

function alertDownloadFile(file) {
  const url = URL.createObjectURL(file);
  const link = document.createElement('a');
  link.href = url;
  link.download = file.name;
  document.body.appendChild(link);
  link.click();
  link.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

function alertChannelLabel(channel) {
  return { whatsapp: 'WhatsApp', sms: 'SMS', email: 'email' }[channel] || String(channel || '');
}

/**
 * Send an alert with the invoice JPEG attached.
 *
 * Primary path: navigator.share({ files, text, title }), which opens the OS
 * share sheet with the invoice attached. The user picks WhatsApp/SMS/email
 * (or another app) and the file travels with the message.
 *
 * Fallback: download the JPEG and open the requested channel deep link. The
 * user attaches the downloaded file there; this is the only option where a
 * static page cannot attach automatically.
 *
 * Returns { ok, mode, file, launched? } and never sends without a generated
 * invoice copy. The caller logs the reminder only when ok is true.
 */
async function sendAlertWithInvoice(inv, channel, message, options = {}) {
  const {
    buildAttachment = buildInvoiceJpeg,
    openChannel = null,
    canShare = data => (typeof navigator.canShare === 'function' && navigator.canShare(data)),
    share = data => (typeof navigator.share === 'function'
      ? navigator.share(data)
      : Promise.reject(new Error('Web Share is not available.'))),
    download = file => alertDownloadFile(file),
    toast = (msg, type) => {
      if (typeof showToast === 'function') showToast(msg, type);
      else console.info(`[alert:${type || 'info'}] ${msg}`);
    }
  } = options;

  const label = alertChannelLabel(channel);
  toast('Preparing invoice copy…', 'info');

  let attachment;
  try {
    attachment = await buildAttachment(inv);
  } catch (err) {
    toast(`Could not create the invoice copy: ${err?.message || err}. The alert was not sent.`, 'error');
    return { ok: false, reason: 'attachment', error: err };
  }

  const file = attachment.file;
  const company = typeof alertCompanyName === 'function' ? alertCompanyName() : 'Kitchenware Rentals Ltd';
  const shareData = {
    files: [file],
    title: `${inv.invoiceNo || 'Invoice'} — ${company}`,
    text: message
  };

  const canShareFn = typeof canShare === 'function' ? canShare : () => false;
  const shareFn = typeof share === 'function' ? share : null;

  if (canShareFn(shareData) && shareFn) {
    try {
      await shareFn(shareData);
      toast(`Share sheet completed for ${label} with the invoice copy.`, 'success');
      return { ok: true, mode: 'share', file };
    } catch (err) {
      if (err && err.name === 'AbortError') {
        toast('Share cancelled — no message was sent.', 'info');
        return { ok: false, mode: 'cancelled', file };
      }
      // Other share errors fall through to the download/channel fallback.
    }
  }

  try { download(file); } catch (err) { /* the channel may still open */ }

  let launched = false;
  if (typeof openChannel === 'function') {
    try { launched = Boolean(openChannel(inv, channel, message)); }
    catch (err) { launched = false; }
  }

  if (launched) {
    toast(`Invoice copy ${file.name} downloaded and ${label} opened — attach it if your app did not auto-attach.`, 'success');
  } else {
    toast(`Invoice copy ${file.name} downloaded, but ${label} could not be opened. Attach it manually.`, 'error');
  }

  return { ok: launched, mode: 'download', file, launched };
}

window.buildInvoiceJpeg = buildInvoiceJpeg;
window.sendAlertWithInvoice = sendAlertWithInvoice;
window.alertDownloadFile = alertDownloadFile;