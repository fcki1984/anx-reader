const { chromium } = require(process.env.PLAYWRIGHT || "playwright-core");
const fs = require("node:fs");
const path = require("node:path");

const sourceDir = path.resolve(__dirname, "../assets/foliate-js/src");
const source = (name) => fs.readFileSync(path.join(sourceDir, name), "utf8");
const check = (condition, message) => {
  if (!condition) throw new Error(message);
};
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function main() {
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM,
    args: ["--no-sandbox", "--disable-dev-shm-usage"],
  });
  try {
    const page = await browser.newPage();
    const pageErrors = [];
    const probes = [];
    await page.exposeFunction("countProbes", () => probes.length);
    page.on("pageerror", (error) => pageErrors.push(error.message));
    page.on("console", (message) => {
      if (message.type() === "error") pageErrors.push(message.text());
    });
    await page.route("**/*", async (route) => {
      const url = route.request().url();
      if (url.startsWith("blob:") || url.startsWith("data:"))
        return route.continue();
      const { hostname, pathname } = new URL(url);
      if (hostname === "probe.invalid") {
        probes.push(pathname);
        return pathname.endsWith(".css")
          ? route.fulfill({ contentType: "text/css", body: "p { color: navy }" })
          : route.fulfill({
              contentType: "image/gif",
              body: Buffer.from("R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==", "base64"),
            });
      }
      if (hostname !== "audit.local") return route.abort();
      const name = pathname.split("/").pop();
      if (!name) {
        return route.fulfill({
          contentType: "text/html",
          body: '<!doctype html><html><body style="margin:0"></body></html>',
        });
      }
      let body = source(name);
      if (name === "epub.js") body += "\nexport { Loader }";
      return route.fulfill({ contentType: "text/javascript", body });
    });
    await page.goto("http://audit.local/");

    // A one-page first chapter starts the actual idle preparation path.
    // Intercept all external traffic, including requests from nested frames.
    const previews = await page.evaluate(async () => {
      const { EPUB } = await import("./epub.js");
      const { Paginator } = await import("./paginator.js");
      const chapter = (head, body) =>
        `<html xmlns="http://www.w3.org/1999/xhtml"><head>${head}</head><body><p>Text</p>${body}</body></html>`;
      const link = '<link rel="stylesheet" href="book.css"/>';
      const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
      const results = [];
      for (const [label, head, body, css] of [
        ["image", "", '<img src="https&#58;//probe.invalid/image.gif"/>'],
        ["stylesheet", '<link rel="stylesheet" href="https://probe.invalid/style.css"/>', ""],
        ["inline", '<style>p{background:url("https://probe.invalid/inline.gif")}</style>', ""],
        ["srcset", "", '<img srcset="https://probe.invalid/srcset.gif 1x"/>'],
        ["archive-css", link, "", 'p{background:url("https://probe.invalid/nested.gif")}'],
        ["import", link, "", '@import "https://probe.invalid/import.css";'],
        ["local", link, '<a href="https://probe.invalid/link">Link</a>', "p{color:navy}"],
      ]) {
        const files = {
          "META-INF/container.xml": '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
          "book.opf": '<package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/><item id="c" href="book.css" media-type="text/css"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
          "a.xhtml": chapter("", ""),
          "b.xhtml": chapter(head, body),
          "book.css": css,
        };
        const book = await new EPUB({
          loadText: async (name) => files[name],
          loadBlob: async (name) => files[name] && new Blob([files[name]]),
          getSize: (name) => files[name]?.length,
        }).init();
        const canPrepare = book.sections[1].canPrepare;
        let allowed;
        book.sections[1].canPrepare = (src) => (allowed = canPrepare(src));
        const count = await window.countProbes();
        const renderer = new Paginator();
        renderer.style.cssText = "width:500px;height:420px";
        document.body.append(renderer);
        renderer.open(book);
        await renderer.goTo({ index: 0 });
        for (let n = 0; n < 100 && allowed == null; n++) await wait(20);
        await wait(80);
        const stage = renderer.shadowRoot.querySelector(".prepared iframe");
        const local = label === "local";
        if (allowed !== local || !!stage !== local || await window.countProbes() !== count)
          throw new Error(`unrequested resource during ${label} preparation, allowed=${allowed}`);
        await renderer.next();
        for (let n = 0; n < 100 && !local && await window.countProbes() === count; n++)
          await wait(20);
        const requests = (await window.countProbes()) - count;
        if (renderer.getContents()[0]?.index !== 1 || (local ? requests !== 0 : requests < 1))
          throw new Error(`incorrect real chapter turn for ${label}, requests=${requests}`);
        results.push({ label, allowed, requestsOnTurn: requests });
        renderer.destroy();
        renderer.remove();
      }
      return results;
    });

    const footnotes = await page.evaluate(async () => {
      history.replaceState(null, "", "?style=%7B%22allowScript%22%3Afalse%7D");
      window.isFootNoteOpen = () => false;
      await import("./view.js");
      const { Loader } = await import("./epub.js");
      const { FootnoteHandler } = await import("./footnotes.js");
      const dialog = document.createElement("div");
      const main = document.createElement("main");
      dialog.append(main);
      document.body.append(dialog);
      const handler = new FootnoteHandler();
      let closeCallbacks = 0;
      let detachedRenders = 0;
      let resizeErrors = 0;
      const onError = (event) => {
        if (event.message?.includes("ResizeObserver")) resizeErrors++;
      };
      window.addEventListener("error", onError);
      const waitForLayout = () =>
        new Promise((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(resolve)),
        );
      const closeDialog = () => {
        if (dialog.style.display !== "block") return;
        dialog.style.display = "none";
        handler.close();
        closeCallbacks++;
      };
      dialog.addEventListener("click", (event) => {
        if (event.target === dialog) closeDialog();
      });
      main.addEventListener("click", (event) => event.stopPropagation());
      handler.addEventListener("close", ({ detail: { view } }) => {
        if (main.contains(view)) main.replaceChildren();
        dialog.style.display = "none";
      });
      handler.addEventListener("before-render", ({ detail: { view } }) => {
        main.replaceChildren(view);
        view.renderer.setAttribute("flow", "scrolled");
        dialog.style.display = "block";
      });

      const items = [0, 1, 2].map((index) => ({
        href: `chapter-${index}.html`,
        mediaType: "text/html",
      }));
      let releases = 0;
      let reclaimed = 0;
      const originalRevoke = URL.revokeObjectURL.bind(URL);
      URL.revokeObjectURL = (url) => {
        reclaimed++;
        originalRevoke(url);
      };
      const loader = new Loader({
        resources: { manifest: items },
        loadText: async (href) =>
          `<html><body><aside id="note">${href}</aside></body></html>`,
      });
      const book = {
        metadata: { language: "en" },
        sections: items.map((item) => ({
          id: item.href,
          size: 100,
          load: () => loader.loadItem(item),
          unload: () => {
            releases++;
            loader.unloadItem(item);
          },
        })),
        resolveHref: (href) => ({
          index: Number(href),
          anchor: (doc) => doc.getElementById("note"),
        }),
        splitTOCHref: (href) => [href, ""],
        getTOCFragment: () => null,
      };
      const anchor = document.createElement("a");
      anchor.setAttribute("role", "doc-noteref");
      for (let index = 0; index < items.length; index++) {
        await handler.handle(
          book,
          new CustomEvent("link", {
            detail: { a: anchor, href: String(index) },
          }),
        );
        const displayed = main.querySelector("foliate-view");
        if (!displayed) throw new Error(`footnote ${index} was not inserted`);
        for (let attempt = 0; attempt < 100; attempt++) {
          if (
            displayed.renderer
              .getContents()[0]
              ?.doc?.body.textContent.includes(items[index].href)
          )
            break;
          await new Promise((resolve) => setTimeout(resolve, 10));
        }
        if (
          !displayed.renderer
            .getContents()[0]
            ?.doc?.body.textContent.includes(items[index].href)
        ) {
          throw new Error(`footnote ${index} content did not load`);
        }
        const renderer = displayed.renderer;
        const render = renderer.render.bind(renderer);
        renderer.render = (...args) => {
          if (!renderer.isConnected) detachedRenders++;
          return render(...args);
        };
        await waitForLayout();
        renderer.getContents()[0].doc.body.click();
        if (dialog.style.display !== "block")
          throw new Error("click inside note dismissed dialog");
        if (releases !== index || reclaimed !== index) {
          throw new Error(
            `replacement ${index} release/url counts: ${releases}/${reclaimed}`,
          );
        }
      }
      const third = main.querySelector("foliate-view");
      third.close();
      third.close();
      if (releases !== 3 || reclaimed !== 3)
        throw new Error("closing twice released resources more than once");
      closeDialog();
      closeDialog();
      await waitForLayout();
      window.removeEventListener("error", onError);
      if (detachedRenders || resizeErrors)
        throw new Error(
          `closed footnote rendered ${detachedRenders} times, resize errors: ${resizeErrors}`,
        );
      if (closeCallbacks !== 1)
        throw new Error(`duplicate close callback: ${closeCallbacks}`);

      // Close during a real delayed Loader load. The request should settle and
      // the late response should be unloaded without reopening the dialog.
      const slowItem = { href: "slow.html", mediaType: "text/html" };
      let finishSlow;
      let slowStarted = false;
      let slowReleases = 0;
      const gate = new Promise((resolve) => {
        finishSlow = resolve;
      });
      const slowLoader = new Loader({
        resources: { manifest: [slowItem] },
        loadText: async () => {
          slowStarted = true;
          await gate;
          return '<html><body><aside id="note">late note</aside></body></html>';
        },
      });
      const slowBook = {
        ...book,
        sections: [
          {
            id: slowItem.href,
            size: 50,
            load: () => slowLoader.loadItem(slowItem),
            unload: () => {
              slowReleases++;
              slowLoader.unloadItem(slowItem);
            },
          },
        ],
        resolveHref: () => ({
          index: 0,
          anchor: (doc) => doc.getElementById("note"),
        }),
      };
      const pending = handler.handle(
        slowBook,
        new CustomEvent("link", {
          detail: { a: anchor, href: "0" },
        }),
      );
      for (let attempt = 0; attempt < 100 && !slowStarted; attempt++)
        await new Promise((resolve) => setTimeout(resolve, 10));
      if (!slowStarted) throw new Error("slow footnote did not start loading");
      closeDialog();
      finishSlow();
      const settled = await Promise.race([
        pending.then(
          () => true,
          () => false,
        ),
        new Promise((resolve) => setTimeout(() => resolve(false), 1000)),
      ]);
      await new Promise((resolve) => setTimeout(resolve, 50));
      if (!settled)
        throw new Error("cancelled footnote request did not settle");
      if (
        dialog.style.display === "block" ||
        main.querySelector("foliate-view")
      ) {
        throw new Error("late footnote reopened dialog");
      }
      if (slowReleases !== 1)
        throw new Error(`late load release count: ${slowReleases}`);
      // Link lookup itself can be asynchronous, before a view even exists.
      let resolveOld;
      const oldTarget = new Promise(resolve => { resolveOld = resolve });
      const link = (href) => new CustomEvent("link", { detail: { a: anchor, href } });
      // Text replacement may still be awaiting the app when Back closes the
      // iframe. Completing that request must not relayout the detached page.
      let finishReplacement;
      const previousReplace = window.replaceChapterText;
      window.replaceChapterText = () =>
        new Promise((resolve) => { finishReplacement = resolve; });
      const replacing = handler.handle(book, link("0"));
      for (let attempt = 0; attempt < 100 && !finishReplacement; attempt++)
        await new Promise((resolve) => setTimeout(resolve, 10));
      if (!finishReplacement) throw new Error("text replacement never started");
      closeDialog();
      finishReplacement();
      await replacing;
      await waitForLayout();
      window.replaceChapterText = previousReplace;
      if (main.querySelector("foliate-view") || dialog.style.display === "block")
        throw new Error("late text replacement reopened a footnote");

      const old = handler.handle({ ...book, resolveHref: () => oldTarget }, link("0"));
      await handler.handle(book, link("1"));
      const current = main.querySelector("foliate-view");
      resolveOld(book.resolveHref("0"));
      await old;
      if (!current || main.querySelector("foliate-view") !== current)
        throw new Error("late href replaced the newer note");
      closeDialog();
      const abandoned = handler.handle(book, link("0"));
      handler.close();
      await abandoned;
      if (main.querySelector("foliate-view") || dialog.style.display === "block")
        throw new Error("note reopened after cancelling link resolution");
      slowLoader.destroy();
      loader.destroy();
      URL.revokeObjectURL = originalRevoke;
      return {
        replacedThreeSections: 2,
        priorUnloads: 2,
        priorURLRevokes: 2,
        repeatedCloseUnloads: 1,
        backdropCloseCallbacks: 1,
        detachedRenders,
        resizeErrors,
        delayedCloseSettled: settled,
        delayedLoadUnloads: slowReleases,
        lateReplacementIgnored: true,
        lateHrefIgnored: true,
      };
    });

    const fixedLayout = await page.evaluate(async () => {
      await import("./fixed-layout.js");
      const pageSource = (label) =>
        URL.createObjectURL(
          new Blob(
            [
              `<!doctype html><meta name="viewport" content="width=100,height=150"><body><p>${label} PAGE_CONTENT</p></body>`,
            ],
            { type: "text/html" },
          ),
        );
      const sections = ["left", "right", "next"].map((name, index) => ({
        id: `${name}.xhtml`,
        pageSpread: index === 0 || index === 2 ? "left" : "right",
        linear: "yes",
        load: async () => pageSource(name),
        unload() {},
      }));
      const book = {
        dir: "ltr",
        rendition: {
          spread: "both",
          viewport: { width: "100", height: "150" },
        },
        sections,
      };
      const createRenderer = () => {
        const renderer = document.createElement("foliate-fxl");
        renderer.style.cssText = "display:block;width:900px;height:400px";
        document.body.append(renderer);
        const loaded = new Map();
        renderer.addEventListener("load", ({ detail: { doc, index } }) =>
          loaded.set(index, doc),
        );
        renderer.open(book);
        return { renderer, loaded };
      };
      const waitFor = async (test, message) => {
        for (let attempt = 0; attempt < 100; attempt++) {
          if (test()) return;
          await new Promise((resolve) => setTimeout(resolve, 20));
        }
        throw new Error(message);
      };
      const right = createRenderer();
      await right.renderer.goTo({ index: 1 });
      await waitFor(
        () =>
          right.renderer.index === 1 &&
          right.loaded.has(0) &&
          right.loaded.has(1),
        "right spread did not load both pages",
      );
      if (
        !right.loaded.get(0).body.textContent.includes("left PAGE_CONTENT") ||
        !right.loaded.get(1).body.textContent.includes("right PAGE_CONTENT")
      ) {
        throw new Error("spread loaded incorrect left/right page content");
      }
      const moves = [];
      right.renderer.addEventListener("relocate", (event) => moves.push(event.detail.index));
      await right.renderer.goTo({ index: 0 });
      await right.renderer.goTo({ index: 1 });
      if (moves.join() !== "0,1") throw new Error("same-spread relocation lost: " + moves);
      right.renderer.style.width = "0px";
      await right.renderer.goTo({ index: 0 });
      if (moves.length !== 2) throw new Error("zero-width view published a position");
      right.renderer.style.width = "900px";
      await waitFor(() => moves.at(-1) === 0, "position not restored after layout");
      await right.renderer.goTo({ index: 1 });
      right.renderer.setAttribute("max-column-count", "1");
      await waitFor(
        () => right.renderer.index === 1,
        "right page lost in single-page layout",
      );
      right.renderer.setAttribute("max-column-count", "2");
      await waitFor(
        () => right.renderer.index === 1,
        "right page lost returning to spread",
      );
      right.renderer.style.cssText = "display:block;width:320px;height:700px";
      await new Promise((resolve) => setTimeout(resolve, 100));
      if (right.renderer.index !== 1)
        throw new Error("right page lost in portrait rotation");
      right.renderer.style.cssText = "display:block;width:900px;height:400px";
      await new Promise((resolve) => setTimeout(resolve, 100));
      if (right.renderer.index !== 1)
        throw new Error("right page lost in landscape rotation");

      const reopen = createRenderer();
      await reopen.renderer.goTo({ index: 1 });
      await waitFor(
        () => reopen.renderer.index === 1 && reopen.loaded.has(1),
        "right page did not reopen",
      );
      if (!reopen.loaded.get(1).body.textContent.includes("right PAGE_CONTENT"))
        throw new Error("reopen showed wrong page content");

      const left = createRenderer();
      await left.renderer.goTo({ index: 0 });
      await waitFor(
        () => left.renderer.index === 0 && left.loaded.has(0),
        "left page did not open",
      );
      left.renderer.setAttribute("max-column-count", "1");
      await waitFor(
        () => left.renderer.index === 0,
        "left page lost in single-page layout",
      );
      left.renderer.setAttribute("max-column-count", "2");
      await waitFor(
        () => left.renderer.index === 0,
        "left page lost returning to spread",
      );
      if (!left.loaded.get(0).body.textContent.includes("left PAGE_CONTENT"))
        throw new Error("left page content changed");
      return {
        leftContent: "left PAGE_CONTENT",
        rightContent: "right PAGE_CONTENT",
        rightLocationAfterRotation: right.renderer.index,
        rightLocationAfterReopen: reopen.renderer.index,
        leftLocationAfterLayouts: left.renderer.index,
      };
    });

    const clicks = await page.evaluate(async () => {
      await import("./view.js");
      window.isFootNoteOpen = () => false;
      const pageSource = (index) =>
        URL.createObjectURL(
          new Blob(
            [
              `<!doctype html><html><body><p>chapter ${index}</p><a href="c10.xhtml">next</a><a role="doc-noteref" href="c0.xhtml">note</a></body></html>`,
            ],
            { type: "text/html" },
          ),
        );
      const sections = Array.from({ length: 11 }, (_, index) => ({
        id: `c${index}.xhtml`,
        size: 50,
        load: async () => pageSource(index),
        unload() {},
      }));
      const view = document.createElement("foliate-view");
      view.style.cssText = "display:block;width:600px;height:420px";
      document.body.append(view);
      await view.open({
        dir: "ltr",
        metadata: { language: "en" },
        rendition: {},
        sections,
        resolveHref: href => ({index: sections.findIndex(section => section.id === href)}),
      });
      let clicks = [];
      view.addEventListener("click-view", (event) => clicks.push(event.detail));
      for (let index = 0; index < 10; index++)
        await view.renderer.goTo({ index });
      view.renderer.dispatchEvent(
        new MouseEvent("click", { clientX: 24, clientY: 28 }),
      );
      if (clicks.length !== 1)
        throw new Error(
          `one tap emitted ${clicks.length} actions after ten chapter changes`,
        );
      clicks = [];
      view.renderer.dispatchEvent(
        new MouseEvent("click", {
          clientX: window.innerWidth + 15,
          clientY: 30,
        }),
      );
      if (
        clicks.length !== 1 ||
        clicks[0].x < 0 ||
        clicks[0].x > window.innerWidth
      ) {
        throw new Error(
          `out-of-window tap was not normalized: ${JSON.stringify(clicks)}`,
        );
      }
      const originalWidth = Object.getOwnPropertyDescriptor(
        window,
        "innerWidth",
      );
      Object.defineProperty(window, "innerWidth", {
        configurable: true,
        value: 0,
      });
      clicks = [];
      view.renderer.dispatchEvent(
        new MouseEvent("click", { clientX: 40, clientY: 30 }),
      );
      Object.defineProperty(window, "innerWidth", originalWidth);
      if (clicks.length !== 1)
        throw new Error(`zero-width tap emitted ${clicks.length} actions`);
      clicks = [];
      const doc = view.renderer.getContents()[0].doc;
      const selection = doc.getSelection();
      selection.selectAllChildren(doc.querySelector("p"));
      doc.body.click();
      selection.removeAllRanges();
      let notes = 0;
      view.addEventListener("link", (event) => {
        if (event.detail.a.getAttribute("role") === "doc-noteref") {
          notes++;
          event.preventDefault();
        }
      });
      doc.querySelector("[role=doc-noteref]").click();
      if (notes !== 1 || clicks.length) throw new Error("selection or footnote turned page");
      doc.querySelector("a").click();
      for (let i = 0; i < 80 && view.renderer.getContents()[0]?.index !== 10; i++)
        await new Promise(resolve => setTimeout(resolve, 20));
      if (view.renderer.getContents()[0]?.index !== 10 || clicks.length)
        throw new Error("ordinary chapter link lost or triggered a page tap");
      view.close();
      view.remove();
      return {
        chapterChanges: 10,
        ordinaryLinkTarget: 10,
        extraTapActions: clicks.length,
        oneTapActions: 1,
        outOfWindowActions: 1,
        zeroWidthActions: 1,
      };
    });

    const mediaOverlay = await page.evaluate(async () => {
      const { View } = await import("./view.js");
      const media = new EventTarget();
      const makeSource = (index) =>
        URL.createObjectURL(
          new Blob(
            [
              `<!doctype html><html><body><p id="target">chapter ${index} media text</p></body></html>`,
            ],
            { type: "text/html" },
          ),
        );
      const sections = [0, 1, 2].map((index) => ({
        id: `s${index}.xhtml`,
        size: 100,
        mediaOverlay: {},
        load: async () => makeSource(index),
        unload() {},
      }));
      const book = {
        dir: "ltr",
        metadata: { language: "en" },
        rendition: {},
        sections,
        media,
        getMediaOverlay: () => media,
        resolveHref: (href) => {
          const index = Number(href.match(/s(\d+)\.xhtml/)[1]);
          return { index, anchor: (doc) => doc.querySelector("#target") };
        },
        isExternal: () => false,
      };
      const view = document.createElement("foliate-view");
      view.style.cssText = "display:block;width:600px;height:420px";
      document.body.append(view);
      await view.open(book);
      const waitForHighlight = async (index) => {
        for (let attempt = 0; attempt < 100; attempt++) {
          const matches = view.renderer
            .getContents()
            .filter((content) =>
              content.doc?.querySelector("#target.-epub-media-overlay-active"),
            )
            .map((content) => content.index);
          if (matches.length === 1 && matches[0] === index) return matches;
          await new Promise((resolve) => setTimeout(resolve, 20));
        }
        throw new Error(`media overlay did not highlight chapter ${index}`);
      };
      media.dispatchEvent(
        new CustomEvent("highlight", { detail: { text: "s0.xhtml#target" } }),
      );
      const firstChapter = await waitForHighlight(0);
      media.dispatchEvent(new CustomEvent("unhighlight"));
      await new Promise((resolve) => setTimeout(resolve, 20));
      const cleared = view.renderer
        .getContents()
        .every(
          (content) =>
            !content.doc?.querySelector("#target.-epub-media-overlay-active"),
        );
      media.dispatchEvent(
        new CustomEvent("highlight", { detail: { text: "s2.xhtml#target" } }),
      );
      const crossChapter = await waitForHighlight(2);
      view.close();
      view.remove();
      if (!cleared)
        throw new Error(
          "media overlay active class remained after unhighlight",
        );
      return {
        firstChapterHighlight: firstChapter,
        unhighlightCleared: cleared,
        crossChapterHighlight: crossChapter,
      };
    });

    check(
      fixedLayout.rightLocationAfterReopen === 1 &&
        fixedLayout.leftLocationAfterLayouts === 0,
      "fixed-layout location assertions failed",
    );
    check(
      mediaOverlay.firstChapterHighlight[0] === 0 &&
        mediaOverlay.crossChapterHighlight[0] === 2,
      "media overlay chapter assertions failed",
    );
    check(pageErrors.length === 0, `browser errors: ${pageErrors.join("; ")}`);
    console.log(
      JSON.stringify({ previews, footnotes, clicks, fixedLayout, mediaOverlay }, null, 2),
    );
  } finally {
    await browser.close();
  }
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
