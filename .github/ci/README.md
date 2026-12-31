# CI- und Build-Infrastruktur

Alles läuft auf **eigenen self-hosted Runnern** (Label `openwrt`), einem
gemeinsamen Pool für dieses Repo und **ddimension/openwrt-addon-feed** (seit
2026-12-28): zehn VMs, n401, n402, n404–n409, n411 und n412. `ddimension` ist ein
**User-Account, keine Org**, Runner sind dort repo-scoped. Im **Pool-Modus**
registriert sich ein freier Runner dort, wo ein Job wartet, baut genau diesen und
meldet sich wieder ab. **Eine leere Runner-Liste ist deshalb normal.** Bedienung:
`~/projects/containers/openwrt-runner/README.md`, Abschnitt „Pool-Modus“.

Die Image-Build-Workflows liegen hier und nicht im openwrt-Fork, obwohl sie
OpenWrt-Quellen bauen: Der Fork hat keine Runner, und Actions ist dort aus.

Zwei Branches = zwei Kanäle des Feeds (Details: Haupt-README, „Branches and
channels“): **`main`** = Entwicklung, **`stable`** = Releases. Beide sind
eigenständige Linien: stable übernimmt per Cherry-Pick oder
`scripts/stable-take.sh` von main, was fertig ist. Ein Push auf stable baut nur;
**publiziert wird stable nur durch einen Release-Tag** `YYYY.MM.DD[.N]`
(`scripts/release-stable.sh`).

Zwei Workflows:
- **`build.yml`** — baut den **Paket-Feed** für den gepushten Branch oder Tag und
  publiziert ihn nach `https://ddimension.github.io/openwrt-repo/<kanal>/<release>/<arch>/`
  (main bei jedem Push, stable nur bei einem Release-Tag); stable zusätzlich in
  den Alt-Pfad `<release>/<arch>/`.
- **`build-device-images.yml`** — baut fertige **Firmware-Images** (chateau,
  nbg7815, nr7101, LTE3301-M209/Q222, lte3301-plus, x86/64) mit wwand-Stack und
  `ddimension-feed`, immer gegen den **stable**-Kanal.

Beide schreiben gh-pages **ausschließlich** über `.github/ci/publish-pages.sh`.

---

## Runner

- Je ein **PVE-OCI-Container** (PVE 9.1+, `pct create <ctid> <oci-image>`), **immer
  unprivilegiert**. Basis: `myoung34/github-runner` + Docker.
- Erstellt aus `~/projects/containers/openwrt-runner/` (Image via `mkimg`) mit
  `pct-create-runner.sh` (CT-Anlage). Registriert repo-scoped, Label **`openwrt`**
  (steht auch in `.github/actionlint.yaml`).
- Verteilung: GitHubs Queue ist pull-basiert → gleiches Label genügt, die Matrix
  verteilt sich selbst; schnellere Box zieht mehr. Mehr Durchsatz = mehr CT-Instanzen
  pro Node, `--cores`/`-j` je Box deckeln (hier `-j10`, 12 P-Cores).

### Harte Regeln / Fallstricke (teuer gelernt)

- **Nie privilegiert.** `--unprivileged 1` immer. Docker im CT braucht
  `--docker` → `nesting=1,keyctl=1`.
- **Ein abgebrochener Job baut weiter.** GitHub beendet den Job, der
  SDK-Container (`docker run` im dockerd des Runners) kompiliert weiter. Mehrere
  davon pro Runner hielten am 2026-11-21 alle Runner stundenlang belegt (Lauf
  44912239746 1 h 15 min `queued`, n401 Last 20 mit drei `make` abgebrochener
  Läufe). Deshalb stoppt jeder Job in `build.yml` und `build-device-images.yml` als ersten Schritt alle noch
  laufenden Container (*Stop containers of earlier jobs*) — ein Runner fährt
  nur einen Job zugleich, alles Laufende ist ein Rest. Von Hand:
  `qm guest exec <vmid> -- docker exec openwrt-runner docker ps`.
- **ulimit:** Der SysV-Docker-Init (`/etc/init.d/docker`) setzt `ulimit -u/-p
  unlimited` → im unprivilegierten LXC „Operation not permitted", Service bricht ab.
  Fix im `openwrt-runner`-Image: alle `ulimit`-Zeilen nicht-fatal machen; zusätzlich
  `lxc.prlimit.nofile`. **Wichtig:** Fix wirkt erst nach `mkimg` (Image-Neubau) —
  ein alter Registry-Stand hat ihn nicht.
- **containerd-Zombie:** *Niemals* `dockerd` manuell starten. Ein zweiter dockerd
  hinterlässt einen verwaisten containerd → der Service-dockerd bringt danach
  „timeout waiting for containerd". Nur der Container-Entrypoint (`START_DOCKER_SERVICE`)
  startet Docker.
- **DHCP braucht AppArmor.** Die Hosts laufen mit `apparmor=0`; PVEs host-managed
  dhclient (via `aa-exec`) scheitert → **statische IP** (`--ip <CIDR> --gw <GW>`).
- **`--data`:** separates Volume unter `/var/lib/docker` (Docker-/Build-I/O),
  rootfs klein (`--disk`, default 4–8 G). Die Cache-Named-Volumes liegen darauf →
  persistent bis CT-Neuerzeugung.
- **Token:** GitHub-**PAT** (fine-grained, Repo-Permission *Administration: RW*) oder
  Registration-Token (`--token-kind reg`, kurzlebig). **Kein** Docker-PAT (`dckr_pat…`)!
- **Geteiltes Checkout-Verzeichnis.** Alle Jobs beider Workflows teilen sich auf
  einem Runner *dasselbe* Workspace-Verzeichnis. Früher checkte
  `build-device-images.yml` per `sparse-checkout` nur `.github` aus; ein danach auf
  demselben Runner laufender Feed-Checkout materialisierte den Rest **nicht**
  zuverlässig zurück → Workspace = nur `.git`/`.github` → `/feed` leer →
  `No feed for package 'apman'` → **alle** Feed-Jobs rot (Symptom:
  `Collecting package info: feeds/wwand` = 0×). Die Ursache ist beseitigt — kein
  Job checkt mehr sparse aus. Trotzdem beginnt **jeder** Job beider Workflows
  identisch mit `rm -rf "${GITHUB_WORKSPACE:?}"/*` + vollem Checkout, damit kein
  alter Workspace-Stand durchschlägt. (`docker cp`/Named-Volumes waren damals eine
  **Fehlspur** — der Bind-Mount war korrekt, nur die Quelle leer.) Eine lokale
  Composite-Action dafür geht nicht: die gibt es erst nach dem Checkout.
- **OpenWrt-Downloads fallen pfadweise aus, Mirrors helfen nur bei Releases.**
  Am 2026-12-31 lieferte `downloads.cdn.openwrt.org` für `snapshots/` HTTP 500
  und war für `releases/25.12-SNAPSHOT/` schnell; `downloads.openwrt.org` hing
  genau dort und lieferte Releases sofort. Fremde Mirrors (halifax, garr, tuna,
  ustc) führen nur nummerierte Releases `releases/X.Y.Z/`; `snapshots/`,
  `releases/25.12-SNAPSHOT/` und `sources/` keiner (ustc leitet `snapshots/`
  per 301 auf den Origin um, Stand 2026-12-31). Darum probieren alle drei
  Download-Stellen mehrere Hosts nacheinander, je zweimal, in der Reihenfolge
  CDN, Mirrors des Pfads, Origin zuletzt (OpenWrts Lastweg zuerst, den Origin
  schonen): SDK (`actions/openwrt-sdk/entrypoint.sh` um `setup.sh`;
  GPG-geprüfte `sha256sums`, ein Mirror kann nichts unterschieben), ImageBuilder
  (`build-imagebuilder.sh`: geprüft gegen die `sha256sums` von CDN bzw. Origin,
  nur wenn beide nicht antworten gegen die des Mirrors, mit Warnung), Quellen im Voll-Build
  (`build-images.sh`: `make download` in bis zu drei Runden vor dem Bau, weil
  `download.pl` je Host nur einen wget-Versuch macht).

Beispiel-Anlage:
```bash
cd ~/projects/containers/openwrt-runner && ./mkimg
./pct-create-runner.sh --storage lvm-thin --ctid 300 --name n1 \
  --token-file github-token --docker --data 80 --ip 10.0.0.51/24 --gw 10.0.0.1 --console
gh api repos/ddimension/openwrt-repo/actions/runners   # online? Label openwrt?
```

---

## Container-Images (`~/projects/containers`)

Beide via `<dir>/mkimg` (Hash-basiert: baut+pusht nur bei Änderung an Dockerfile/
packages/Base-Digest) nach `image-registry.ddimension.net/myadmin/…`.

- **`openwrt-runner`** — `FROM myoung34/github-runner` + ulimit-Fix. Nur Runner +
  Docker (bewusst **keine** Build-Deps: gebaut wird in gh-action-sdk bzw.
  `openwrt-builder`).
- **`openwrt-builder`** — `FROM debian:trixie-slim` + volle OpenWrt-Build-Deps +
  Nicht-root-User `builder` (uid 1000). Für Voll-Image-Builds. (Registry hat kein
  debian-Mirror → Basis direkt von Docker Hub.)

---

## gh-pages: ein Schreiber (`publish-pages.sh`)

Layout der Site:

```
/keys/…                        Signaturschlüssel (nur überlagert, nie gelöscht)
/main/<release>/<arch>/        Entwicklungskanal   (nur main-Läufe)
/stable/<release>/<arch>/      Release-Kanal       (nur Release-Tag-Läufe)
/<release>/<arch>/             Alt-Pfad = Kopie von stable (nur Release-Tag-Läufe)
/images/<gruppe>/<base>/       Device-Images (build-device-images.yml)
```

- **`SRC=DEST` ersetzt genau `DEST`, sonst nichts.** Der andere Kanal und die
  Images bleiben stehen. Es gibt **keine** Bereinigung der Wurzel mehr: main und
  stable publizieren jeweils mit dem Skript *ihres* Branches, eine Keep-Liste in
  der älteren Version würde löschen, was die neuere angelegt hat. Entfernen nur
  explizit mit `--remove`.
- **Guards:** ein Feed-Ziel wird nur mit `SRC/packages.adb` ersetzt, ein
  `images/`-Ziel nur mit mindestens einem sysupgrade-Image (`*sysupgrade*`,
  auf x86 `*-combined*.img.gz`: x86 hat keine Datei dieses Namens, sein
  sysupgrade nimmt das combined-Image — bis 2026-12-03 blieb x86 deshalb
  ungeschrieben). Ein halb gescheiterter Lauf überschreibt keinen guten Stand.
- **Nebenläufigkeit:** Push als Compare-and-Swap (`--force-with-lease` gegen den
  Commit, auf dem die neue Site gebaut wurde); wer verliert, liest neu, wendet
  seine Änderung erneut an und versucht es wieder (bis 10×). **Keine**
  `concurrency`-Gruppe dafür: GitHub hält pro Gruppe nur *einen* wartenden Lauf
  und bricht den älteren wartenden ab — ein wartender stable-Publish ginge
  verloren.
- **Ein orphan-Commit** (Branch wächst nie), erzeugt im Clone des aktuellen
  Stands → ein Push überträgt nur neue Objekte.
- **`.published`** in jedem ersetzten Verzeichnis:
  `<UTC-Zeit> <kanal> <quell-commit> <run-id>`. Daraus kommen die Daten in den
  Verzeichnis-Indexen (die mtime wäre für alles, was der Lauf nicht geschrieben
  hat, die Checkout-Zeit), und darauf wartet der zyxel-Leg.
- **Versionshistorie: die letzten 10 je Paket.** Ein Feed-Ziel wird nicht mehr
  stumpf ersetzt: vorhandene `.apk` werden beiseitegelegt, der frische Baum
  kopiert, die alten Versionen zurückgelegt (gleicher Dateiname → der frische
  gewinnt) und dann auf die neuesten N je Paketname gekürzt —
  `--keep 'main/*=10' --keep 'stable/*=10'` setzt `publish-feed.sh`
  (`KEEP_VERSIONS`), der Alt-Pfad behält wie bisher eine. Danach baut
  `.github/ci/apk-retention.sh` **packages.adb neu und signiert ihn** (das
  kann `apk mkndx` nur über alle Dateien auf einmal, `-x` hängt nicht an) und
  erzeugt `index.json` mit upstreams `make-index-json.py` (vendort) sowie
  `versions.json`/`.versions.tsv` mit Version, Bauzeit (aus dem Paket) und
  Erst-Veröffentlichung je Datei. Die Verzeichnis-Listings zeigen das statt
  eines Datums für alles. Scheitert der Schritt, scheitert der Publish —
  ein Index, der auf fehlende Dateien zeigt, wäre schlimmer als kein Update.
  **Pakete, die der Build nicht mehr erzeugt, fallen raus** (nach der
  Aufteilung also apman & Co.): mitgenommen wird nur, wovon der frische Baum
  mindestens eine Version enthält.
- **GitHub-Release als Archiv.** Bei einem Release-Tag haengt
  `.github/ci/release-assets.sh` zusaetzlich an das GitHub-Release: je Baum ein
  `<release>-<arch>.zip` (alle `.apk`, signierte `packages.adb`, `index.json`),
  die losen `ddimension-feed-<release>-<arch>.apk`, die Host-Tools — und aus
  `build-device-images.yml` die fertigen Images desselben Releases
  (`needs.feed.outputs.tag`). Gruende: Release-Assets zaehlen **nicht** gegen
  das 1-GB-Limit der Pages-Site, sie ueberleben das Zehner-Fenster im Baum, und
  eine Firmware-Datei gehoert auf eine Release-Seite. Es ist ausdruecklich
  **kein** installierbares Repo: die Assets eines Tags liegen in einem flachen
  Namensraum (gleicher Paketdateiname ueber acht Archs kollidiert), und apk holt
  Paketdateien relativ zum Index. Der Schritt ist nicht fatal — schlaegt der
  Upload fehl, steht der Feed trotzdem (`::warning`), und `RELEASE_ASSETS=0`
  schaltet ihn ab. Gezippt wird im apk-tools-Container, weil das Runner-Image
  kein `zip` zusichert; die REST-Aufrufe macht `curl` (kein `gh`, kein `jq`).
- **apk im Publish-Job:** die Runner haben kein apk v3, das SDK-apk nur in
  einem fertigen SDK-Baum. Der Publisher startet deshalb
  `image-registry.ddimension.net/myadmin/apk-tools` (Alpine + python3,
  `~/projects/containers/apk-tools`); der Job loggt sich dafür in die Registry
  ein und bekommt `PRIVATE_KEY` — denselben Schlüssel, mit dem das SDK den
  frischen Index signiert. Ohne Schlüssel bricht der Publisher ab
  (`PAGES_ALLOW_UNSIGNED=1` nur für Tests gegen ein Bare-Repo).
- **Token** nur über env-gescopte git-Config (`GIT_CONFIG_*`), nie in einer
  Clone-URL — die landete früher in `.git/config` im persistenten Workspace. Der
  erste, leere Eintrag leert die Header-Liste: actions/checkout hinterlegt selbst
  einen Authorization-Header, und zwei davon beantwortet GitHub mit „Duplicate
  header“ (HTTP 400). Zusätzlich checken die Publish-Jobs mit
  `persist-credentials: false` aus, und das Skript verlässt als Erstes das
  Workspace-Repo.
- **Nur der neueste Commit publiziert:** der publish-Job von `build.yml`
  vergleicht `GITHUB_SHA` mit der Spitze des Branches. Ein Re-Run eines älteren
  Laufs baut, publiziert aber nicht — sonst rollte er den Kanal zurück, mit dem
  Skriptstand seines alten Commits.
- **Alte Läufe nie re-runnen.** Ein Lauf von *vor* der Kanal-Trennung hat noch den
  alten Publish mit Keep-Liste (`keys|index.html|images|openwrt-*|snapshot`) und
  force-pusht ohne Lease — er löscht `main/` und `stable/`. Dasselbe gilt für
  einen Dispatch auf alten Branches, die noch das alte `build.yml` tragen.

Nicht mehr gebautes Release entfernen (lokal, eigenes Token):
```bash
GITHUB_REPOSITORY=ddimension/openwrt-repo GH_TOKEN="$(gh auth token)" \
  .github/ci/publish-pages.sh -m "drop openwrt-24.10" \
  --remove main/openwrt-24.10 --remove stable/openwrt-24.10 --remove openwrt-24.10
```

Lokal testen: `PAGES_REMOTE=/pfad/zu/bare.git PAGES_BACKOFF="1 2"` richtet das
Skript auf ein Bare-Repo statt auf GitHub.

---

## Workflow 1: `build.yml` (Paket-Feed)

- **Auslöser:** Push auf `main` oder `stable` (reine `.md`-Pushes nicht:
  `paths-ignore`), Release-Tags `20[0-9][0-9].[0-9][0-9].[0-9][0-9]*` (für Tags
  gelten keine Pfadfilter), `workflow_dispatch`.
- **Publiziert wird:** main-Push → Kanal main; Release-Tag → Kanal stable. Ein
  Push auf den stable-Branch und ein Dispatch auf einem anderen Branch bauen nur.
  `DDIMENSION_FEED_CHANNEL` (Workflow-env: Tag oder stable → stable, sonst main)
  bestimmt Publish-Ziel und die URL, die `ddimension-feed` auf Geräten einträgt.
- **Concurrency je Ref** (`build-<ref>`, cancel-in-progress): ein neuer main-Push
  bricht nur den laufenden main-Build ab, nie stable oder einen Tag-Lauf.
- **`publish-feed.sh`** verweigert (Warnung, exit 0) für main einen Lauf, dessen
  Commit nicht mehr die Spitze ist, für stable einen Tag, der nicht mehr auf den
  Lauf-Commit zeigt oder hinter dem schon ein neuerer Release-Tag steht.
- **Paketliste:** `.github/ci/packages` (auch Default von `scripts/local-build.sh`).
  Leer = Fehler, denn eine leere `PACKAGES` baut im SDK den ganzen Feed.
- Baut via **gevendorter** `openwrt/gh-action-sdk` (`.github/actions/openwrt-sdk`),
  Matrix Release × Arch. **Docker-basiert** (`docker build` des SDK-Images aus
  `ghcr.io/openwrt/sdk:<arch>`, dann `docker run`) → Runner braucht Docker.
  **Kein docker.io mehr:** qemu/buildx und der docker.io-Login sind raus — sie
  zogen `tonistiigi/binfmt` und `moby/buildkit` von docker.io, und deren
  TLS-Timeouts legten ganze Matrizen still (36185475232, 36190510953,
  36201899551, 36208538174). Der Feed-Build spricht jetzt nur ghcr.io + github.com.
- **Parallelität:** `make -j` im Container kommt als `NPROC` aus dem Workflow, der
  die cgroup-Quota des Runner-CT liest — `nproc` im verschachtelten Container
  meldet die Kerne der ganzen Node und baut massiv überparallel.
- **`-j1`-Wiederholung:** scheitert ein Paket, baut der Entrypoint es **einmal
  seriell** nach, bevor das Leg rot wird. Grund ist hostapds
  `PKG_PARALLEL_VARIANTS`: seine Varianten teilen sich `$(TMP_DIR)/<pkg>.list`
  und dieselben Ausgabe-apks (`hostapd-utils`, `wpa-cli`, `eapol-test`), was das
  Feature ausdrücklich verbietet → „mv: cannot stat …hostapd-utils.list" bzw.
  „Package wpa-cli is missing dependencies". Nur snapshot betroffen, nur
  gelegentlich. Wer serielle Wiederholung braucht, sieht das als Warnung im Log.
- **Log-Artefakt bei rotem Leg:** `logs-<release>-<arch>` enthält die
  Per-Paket-Logs (`logs/package/…/compile.txt`) — dort steht der echte
  Compiler-Fehler, den das Job-Log nur als „failed to build" zeigt.
- **Cache** (node-lokale Named Volumes, arch-übergreifend geteilt, angelegt+gechownt
  auf uid 1000): `openwrt-dl`→`/dl`, `openwrt-ccache`→`/ccache`.
  - dl: OpenWrt nutzt `$(TOPDIR)/dl` → im Entrypoint `dl`→`/dl` symlinken.
  - ccache: OpenWrt ignoriert die `CCACHE_DIR`-Env und nutzt `$(TOPDIR)/.ccache`
    (rules.mk) → `.ccache`→`/ccache` symlinken (nicht via Env!).
- SDK-Release-Images cachet Docker auf dem Node automatisch → **kein
  `docker image prune -a`.**
- **Host-Werkzeuge:** ein Paket kann neben seinen apks ein Programm für den
  PC bauen und nach `$(BIN_DIR)` legen (heute `wwand-rsim`: `rsim-card`
  statisch, nur x86_64, per `Hooks/Compile/Post`). Der Collect-Schritt sammelt
  es als `public/tools/<arch>/`, `publish-feed.sh` veröffentlicht es als
  `tools/<kanal>/<arch>/`, und die Startseite verlinkt es mit dem Hinweis, dass
  es auf dem SIM-Host in den PATH gehört. `publish-pages.sh` hat dafür einen
  eigenen Guard: kein `packages.adb`, kein sysupgrade-Image — aber leer darf
  das Verzeichnis nicht sein, sonst bleibt der publizierte Stand stehen.
- **publish**-Job: auch wenn einzelne Legs rot sind (`!cancelled()`); Legs ohne
  Artefakt behalten ihren publizierten Stand. Ruft `publish-pages.sh` mit
  `<kanal>/<release>/<arch>` je gebautem Leg, bei stable zusätzlich `<release>/<arch>`.

---

## Workflow 2: `build-device-images.yml` (Firmware-Images)

**Auslöser:**
- **Automatisch** nach jedem erfolgreichen Feed-Lauf (`build`) eines
  **Release-Tags** — via `workflow_run` (nur bei `conclusion == success`; der
  `branches`-Filter greift auf `head_branch`, bei Tag-Läufen der Tag-Name).
  main-Läufe und Pushes auf den stable-Branch lösen nichts aus.
  `concurrency` verhindert Stapeln.
- **Manuell:** `gh workflow run build-device-images.yml -R ddimension/openwrt-repo --ref main`
  (`-f testing_kernel=true`: nur die master-Voll-Builds mit Testkernel; stable- und
  zyxel-Legs übersprungen, kein Publish; `-f only=<slug>`: nur dieser Leg,
  z.B. `nbg7815` nach einem Push auf seinen PR-Branch — publiziert wird dann nur
  sein `images/<slug>/`, die anderen Verzeichnisse bleiben stehen).

**`workflow_run`-Semantik:** GitHub führt immer die Workflow-Datei und den Checkout
des **Default-Branch (main)** aus. Die Skripte unter `.github/ci` kommen also von
main (Änderungen wirken sofort), die Pakete kommen explizit aus stable
(`FEED_CHANNEL: stable` im Workflow-env).

**Ein Feed-Commit je Lauf:** Der `feed`-Job löst ihn einmal auf — nach
`workflow_run` den `head_sha` des Feed-Laufs, von Hand den Commit des neuesten
Release-Tags (nicht die Spitze von stable — die kann unveröffentlichte
Vorbereitung tragen).
Voll-Builds pinnen ihn, der zyxel-Leg wartet auf seinen `.published`-Stempel,
`publish-images` stempelt die Images mit ihm. Ohne grünen Feed-Lauf (Job
`feed` übersprungen) wird nichts gebaut und nichts publiziert.

**Skripte von main, Pakete eines Releases:** Was die Skripte von einem Paket
verlangen, das erst nach dem gebauten Release in den Feed kam, verlangen sie
nur, wenn der gepinnte Stand es hat. Bisher ist das strongSwan mit VoWiFi
(seit 2026-11-21 auf main, in keinem Release bis 2026.11.16): `build-images.sh`
installiert die Feed-Kopie nur, wenn `feeds/wwand/strongswan` existiert, und
prüft nur dann eap-aka/ext-aka/p-cscf/epdg-idr nach defconfig;
`build-imagebuilder.sh` nimmt die VoWiFi-Pakete nur, wenn der stable-Baum
`strongswan-mod-ext-aka` anbietet. Sonst scheiterte jeder Leg eines älteren
Releases, ohne etwas zu bauen (2026-12-31, Lauf 52929932592).

**Ort der Images:**
- dauerhaft auf gh-pages unter `images/<gruppe>/<base>/`
  (`<gruppe>` = chateau | nbg7815 | nr7101 | lte3301 | x86 | zyxel, `<base>` = OpenWrt-Basis master |
  stable), flach, ohne Paket-Repo, mit `.published`;
- als **Run-Artefakte** `images-<gruppe>-<base>` (Retention **30 Tage**,
  `if-no-files-found: warn`). Holen:
  `gh run download <run-id> -R ddimension/openwrt-repo -n images-zyxel-stable`
  (bei „path traversal" das Artefakt-Zip roh über die API ziehen —
  `gh api …/artifacts/<id>/zip`). Dateibaum im Artefakt: Voll-Build
  `<target>-<subtarget>/…`, ImageBuilder `ramips-mt7621-<base>/…`, jeweils
  `…-sysupgrade.bin` + `.manifest` (Paketliste inkl. wwand-Stack).

`master`/`stable` in den Matrizen ist die **OpenWrt-Basis**, nicht der Feed-Kanal.
Die Namen bleiben, weil Volumes (`owrt-src-<slug>-<base>`, `owrt-ib-<base>`) und
Artefakte daran hängen — ein Rename kostet den chateau-Leg sein warmes `build_dir`
(~12 h Kaltbau).

### Voll-Buildroot (chateau, nbg7815, nr7101, lte3301, x86)

Kein ImageBuilder möglich: die Geräte gibt es **nur in PR-Branches** des Forks
`ddimension/openwrt` (chateau zusätzlich Kernel-Patch `routerbootpart.c`, eigenes
DTS, LZMA-Loader). Quellen:
- **chateau master:** Fork-Branch `chateau-ci` = openwrt main + Device-Support
  (#24335) + QCA8081-2.5G-TX-Clock-Fix (#24566) + ath11k-Reboot-Fix (#24601). Die
  einzelnen PR-Branches bleiben sauber für upstream; `chateau-ci` trägt alle drei,
  damit das Image wirklich läuft.
- **chateau stable:** Fork-Branch `chateau-stable-backport` = `openwrt-25.12` + PR
  gecherry-pickt. Konflikte beim Backport in `02_network` und `11-ath11k-caldata`
  (master gruppiert dort andere Geräte) → nur den Chateau-Block einfügen,
  master-Kontext weglassen.
- **nbg7815 (nur master):** Fork-Branch `nbg7815-update` = openwrt#24881
  (Bluetooth, 160-MHz-Boardfile-Schalter, PSKEY-Kopie aus dem Stock-Slot; LEDs,
  Lüfter und Temperatursensor sind schon in main). `config.nbg7815` legt
  `bluez-utils`, `bluez-daemon` und `squashfs-tools-unsquashfs` ins Image, die
  der PR selbst nicht mitliefert. Für stable gibt es keinen Backport-Branch.
- **nr7101 (master + stable):** **kein** Fork-Branch — Quelle ist upstream
  (`main` bzw. `openwrt-25.12`), und die eine Änderung kommt als
  `PATCH=.github/ci/nr7101-lte-power.patch` (Matrix-Schlüssel `patch:`, von
  `build-images.sh` per `git apply --index` auf den Checkout angewandt):
  Modem-Power (GPIO 18) wird vom DT-Hog zur exportierten `gpio-export`-Leitung
  `lte_power` mit demselben Default-Pegel, plus passender `gpio_switch`. Ohne das
  hält der Kernel die Leitung, sie fehlt in `/sys/class/gpio`, und wwand kann das
  Modem nur resetten statt power-cyclen. Der Patch appliziert auf beide Basen;
  verschiebt upstream den Kontext, scheitert der Leg laut — dann Patch neu
  erzeugen (er liegt in keinem Branch). Das Gerät lief vorher im zyxel-Leg
  (ImageBuilder), der keinen eigenen Kernel bauen kann.
- **x86 (nur master, x86/64 `generic`, der HP EliteBook 850 G7):** **kein**
  Fork-Branch und kein Patch — Quelle ist upstream `main`. Der EliteBook braucht
  `CONFIG_ACPI_EC=y`: ohne EC-Treiber tut HPs WWAN-Power-Resource nichts, das
  Modem bleibt über `reboot` und `poweroff` bestromt, und ein hängendes kommt
  nur nach 30 s Power-Taste zurück (wwand `docs/gotchas.md`). Das setzt
  upstream seit `92fb906e` „x86: enable ACPI EC support" (2026-12-10) selbst in
  `target/linux/x86/64/config-6.18`; der frühere Backport-Patch
  `x86-acpi-ec.patch` ist entfallen (er applizierte danach nicht mehr). `config.x86`
  legt WLAN (AX201), USB-NIC, i915, t7xx und das HP-Unlock-Modul ins Image.
  Nach gh-pages (`images/x86/master/`) gehen nur die beiden UEFI-Images
  (`ext4-combined-efi` für eine mit einem anderen OS geteilte Platte,
  `squashfs-combined-efi` sonst): x86 baut zwölf Images und Tarballs, ~175 MB
  pro Basis, die Pages-Site hält 1 GB und trug am 2026-12-03 schon ~680 MB.
  Der Rest bleibt im Artefakt des Laufs.
  Letzteres kommt aus dem **privaten** Repo
  `ddimension/hp_elitebook_850_g7_wwan_unlock` (Matrix-Schlüssel
  `private_feed:`): der Workflow klont es **auf dem Runner** mit dem
  Read-only-Deploy-Key im Secret **`HP_UNLOCK_DEPLOY_KEY`** (GitHubs Host-Key
  fest eingetragen, der Schlüssel nur für die Dauer des Clones auf der Platte)
  und gibt den Klon dem Container read-only als `src-link`-Feed unter
  `/extrafeed`. Kein Schlüssel im Container — der hat auch kein `ssh`.
  Fehlt das Secret, bricht der Leg vor dem Container mit einer Fehlermeldung ab. Das Modul baut nur mit
  `CONFIG_ACPI_EC=y` (`#error` sonst).
- **lte3301 (nur master):** Fork-Branch `lte3301` für **LTE3301-M209/Q222** —
  Geräte, die es upstream **nicht** gibt. Der Branch ist der Stand von
  openwrt/openwrt#25670 (DTS `mt7620n_zyxel_lte3301-{m209,q222}.dts` mit dem
  Switch unter DSA, mt7620-Image-Rezepte, U-Boot-Patch, jboot-tools) plus zwei
  Commits, die nicht in den PR gehören: openwrt/openwrt#24724 (FE/ESW/PPE-Reset
  beim Neustart — ohne ihn kann das Ethernet unter DSA nach einem warmen
  Neustart tot bleiben, laut #24493 ausdrücklich nicht dessen Umfang) und
  `CI ONLY` jbootimage für `u-boot-install.bin`, solange
  openwrt/firmware-utils#81 offen ist. Target ramips/**mt7620** (nicht mt7621
  wie der LTE3301-**PLUS**, der weiter im zyxel-ImageBuilder-Leg läuft);
  Paket-Arch bleibt `mipsel_24kc`. Nur master, der Branch sitzt auf openwrt
  main. Ein früherer Stand des Branches trug in `feeds.conf.default` eine
  eigene wwand-Zeile; `build-images.sh` entfernt vorhandene wwand-Feeds
  weiterhin, bevor es den gepinnten anhängt — sonst stünde der Feed zweimal
  drin und welcher Klon gewinnt, entschiede `scripts/feeds` statt wir.
- **wwand-Feed:** `src-git` dieses Repos, gepinnt auf den Feed-Commit des
  Laufs (`…openwrt-repo.git^<sha>`). `scripts/feeds` merkt sich die Quelle
  (`feeds/wwand.tmp/location`) und klont bei Änderung neu — aber es schreibt
  sie VOR dem Klonen, und einen einmal geklonten Pin aktualisiert es nie.
  Bricht ein Lauf zwischen clone und checkout ab, stünde feeds/wwand stumm auf
  dem falschen Baum; `build-images.sh` vergleicht deshalb vor `feeds update`
  HEAD mit dem Pin und wirft den Klon im Zweifel weg.
- Stack: `.github/ci/config.wwand` (inkl. `ddimension-feed` und `lldpd`, das
  in jedes Image gehört: per LLDP meldet sich ein Testgerät am Switch, auch
  wenn seine LAN-Adresse nach einem Upgrade nicht mehr stimmt; der
  ImageBuilder-Leg zyxel führt es in `PKGS` von `build-imagebuilder.sh`). Skript:
  `.github/ci/build-images.sh`.
- **Zusatz je Gerät:** `.github/ci/config.<slug>` wird, falls vorhanden, nach
  `config.wwand` angehängt (`$SLUG` = Matrix-Slug, aus dem Workflow gereicht) —
  heute `config.chateau` mit `kmod-usb-serial-ftdi` + `usb-modeswitch`, `config.nbg7815` mit
  bluez + unsquashfs und `config.nr7101` mit
  `kmod-qmi_wwan_q` + `wwand-datapath-rmnet_nss` (für den hwtest-Schritt
  `vendorqmap`; das Modul lädt nicht beim Booten, ab Werk behält `qmi_wwan`
  das Modem). Weil die Images gegen Feed **stable** bauen, die `config.*`
  aber von main kommen, darf ein neues Paket hier erst stehen, wenn es auf
  stable liegt — sonst scheitert der Leg an der Prüfung unten. Andere Legs bleiben
  unberührt. `build-images.sh` prüft nach `defconfig`, dass jedes
  `CONFIG_PACKAGE_…=y` daraus wirklich gesetzt ist: ein Symbol, das das Target
  nicht kennt, verschwindet dort still.
- **Mehrere Geräte in einem Leg** (`devices: a b`, heute nur lte3301): die
  Profil-Symbole `CONFIG_TARGET_<t>_<st>_DEVICE_<name>` liegen alle in **einer**
  kconfig-`choice` ("Target Profile") — ein zweites `=y` überschreibt dort nur
  das erste, `defconfig` behielte das **letzte** Gerät. `build-images.sh` schaltet
  ab zwei Geräten deshalb auf `CONFIG_TARGET_MULTI_PROFILE=y` +
  `CONFIG_TARGET_DEVICE_<t>_<st>_DEVICE_<name>=y` um (die defaulten nur unter
  `TARGET_ALL_PROFILES` auf `y`, es kommt also kein fremdes Gerät dazu) und prüft
  nach `defconfig` die passende Form. Ein-Geräte-Legs behalten die alte Form,
  damit ihr warmer Baum nicht wegen eines Config-Wechsels neu baut.
- Cache: `owrt-src-<slug>-<base>` (Quellbaum **inkl. build_dir/staging** persistent) +
  geteilt `owrt-dl`/`owrt-ccache`. `CONFIG_CCACHE_DIR=/ccache`, `dl`→`/dl`.
- **`apk mkpkg` verklemmt sich mit fakeroot 1.37 — Ursache gefunden.** Der
  `nr7101 stable`-Leg hing viermal (2026-10-04/06) an derselben Stelle:
  `package/libs/toolchain`, Last 0.00, der fakeroot-Wrapper in `pipe_read`
  **ohne eigenen apk-Prozess**, `faked` idle in `do_select` — der Wrapper
  bekommt den Key nie, auf den seine Kommandosubstitution wartet. Es ist kein
  Parallelitätsrennen: es reproduziert mit `-j1` aus einem sauber gekillten
  Baum. Die Korrelation über unsere Legs ist exakt:

  | Leg | Quelle | fakeroot | |
  |---|---|---|---|
  | nr7101 master | upstream main | 2.1.3 | grün |
  | nr7101 stable | upstream openwrt-25.12 | **1.37.1.2** | hing |
  | chateau stable | Fork `chateau-stable-backport` | 2.1.3 | grün |
  | chateau master, nbg7815, lte3301 | Forks | 2.1.3 | grün |

  Jeder Leg mit 2.1.3 baut, der einzige mit 1.37.1.2 hing. Die Fork-Branches
  tragen den Bump schon, upstream 25.12 nicht — deshalb bekommt der eine Leg,
  der von upstream 25.12 baut, den Backport `.github/ci/fakeroot-2.1.3.patch`
  (erzeugt als `git diff openwrt-25.12 main -- tools/fakeroot`). `PATCH` ist
  dafür jetzt eine **Liste**: der Leg wendet DTS-Änderung und fakeroot-Backport
  nacheinander an. Bumpt 25.12 fakeroot selbst, appliziert der Patch nicht mehr
  und der Leg scheitert laut — so soll man es merken.
- **Hänger beim Packen, zweiter Versuch mit `-j1`.** Am 2026-10-04 stand der
  `nr7101 stable`-Leg (Lauf 37194316303) 45 min ohne CPU-Last in **zwei
  parallelen** `apk mkpkg` unter fakeroot (`pipe_read`, die `faked` in
  `do_select`) — und zwar **mit** gesetztem `--ulimit nofile`, die fd-Limit-
  Erklärung von früher deckt also nicht alles ab. `build-images.sh` wertet
  deshalb rc=124 (Wachhund) anders als einen echten Fehler: einmal aufräumen
  (`pkill` auf `apk mkpkg`/`faked`) und `make -j1` nachschieben. An der Stelle
  ist der Baum praktisch fertig, serialisiert kostet das Minuten.
- **`--ulimit nofile=1024:1048576`** an beiden `docker run` (Voll-Build und
  ImageBuilder): Dockers quasi-unbegrenztes fd-Limit lässt fakeroot/`apk mkpkg`
  in der fd-close-Schleife hängen. Der kalte `nr7101 stable`-Leg (Lauf
  36208553999) stand deshalb 45 min ohne CPU in zwei `apk mkpkg`, bis der
  Stall-Wachhund abbrach. Die lokalen Skripte setzen es seit langem.
- **Lokal nachbauen:** `scripts/local-image-build.sh` (podman/docker, Resume,
  ccache-Ordner, andere Geräte/Archs) — Doku im Haupt-README.

**Backport pflegen** (wenn sich der PR ändert): PR neu auf `openwrt-25.12` cherry-picken,
Konflikte wie oben lösen, `chateau-stable-backport` force-pushen.

### zyxel (lte3301-plus) — ImageBuilder

**Upstream** und ohne eigene Source-Änderung → offizieller ramips/mt7621-ImageBuilder
(snapshot bzw. neuestes `25.12.x`), **kein** Toolchain-Build. Der NR7101 baut seit
seiner DTS-Änderung im `fullbuild`-Leg. wwand kommt **signiert** aus gh-pages:
- apk-IB nutzt die Datei **`repositories`** (eine `packages.adb`-URL je Zeile) und
  vertraut allen **`.pem`** in `keys/`; `CONFIG_SIGNATURE_CHECK=y` (default) prüft.
- Also: `keys/ddimension.pem` + `…/stable/<snapshot|openwrt-25.12>/mipsel_24kc/packages.adb`
  an `repositories` anhängen.
- **Warten auf den Feed:** der Job pollt
  `…/stable/<release>/mipsel_24kc/.published`, bis dort der Feed-Commit steht
  (max. 20 min, `curl --max-time 20` je Abfrage, danach Warnung und Bau gegen den
  publizierten Stand). Früher: die Pages-Build-API — ungenau, sobald ein
  main-Publish dazwischenkommt.
- Arch mt7621 = `mipsel_24kc`. Skript: `.github/ci/build-imagebuilder.sh`
  (Paketliste `PKGS`, inkl. `ddimension-feed`).

---

## Betrieb — Kurzreferenz

- **stable füttern:** `git cherry-pick -x` auf stable, oder `scripts/stable-take.sh
  <paket>…` / `--ci` (`.github/`) / `--all` (merge main) — ein Push baut nur.
- **Release:** `scripts/release-stable.sh [<commit>]` (Tag auf stable, Default die
  Spitze; fragt vor dem Push; verweigert Commits nicht auf origin/stable, ohne
  grünen Build, schon released, oder mit `_p`/`_pre`-Versionen — `--allow-dev`).
  Nur der Tag wird gepusht; der Tag-Lauf publiziert stable.
- **wwand/LuCI-Quelle pinnen:** `scripts/bump-source.sh <paket> <tag|commit>` auf
  dem Feed-Branch, für den es ist — Kanal aus dem Branch (`--channel`): stable
  pinnt Quell-stable (`vX.Y.Z` → `X.Y.Z`, danach `X.Y.Z_pN`), main pinnt
  Quell-main (ab Marker `vX.Y.Z-dev` → `X.Y.Z_preN`); der Commit muss auf dem
  gleichnamigen Quell-Branch liegen. `PKG_RELEASE:=1`, Mirror-Hash im
  SDK-Container; stellt das Makefile wieder her, wenn der Hash scheitert.
  Verweigert gleiche Version für anderen Commit und Rückschritte (`--force`).
  `--dry-run` zeigt nur, was es täte.
- **Feed-Build von Hand:** `gh workflow run build.yml -R ddimension/openwrt-repo --ref stable`
  (bzw. `--ref main`). Nötig u. a., wenn ein neuer Branch ohne neue Commits
  gepusht wurde — GitHub startet dann wegen `paths-ignore` ggf. keinen Lauf.
- **Image-Build starten:** `gh workflow run build-device-images.yml -R ddimension/openwrt-repo --ref main`
- **Was ist live?** `curl -s https://ddimension.github.io/openwrt-repo/stable/openwrt-25.12/x86_64/.published`
- **Runner-Status:** `scripts/ci-runners.sh` — je Runner der Job, den er gerade
  fährt (Lauf, Leg, Laufzeit), dazu die Legs ohne Runner, die fertigen Legs und
  die aktiven Läufe. Roh: `gh api repos/ddimension/openwrt-repo/actions/runners`.
  Zeigt die Liste einen Runner als **busy ohne Job**, ist es die Karteileiche
  eines verschwundenen Hosts: GitHub hält dessen Zuweisung bis zum Ablauf seiner
  Frist (bis zu einer Stunde), solange verweigert das Deregistrieren mit
  „currently running a job", und weder `gh run cancel` noch `force-cancel`
  beschleunigen das — ein abgebrochener Lauf gilt erst als beendet, wenn der
  Runner es quittiert.
- **Workflows linten:** `docker run --rm -v "$PWD:/repo:ro" -w /repo rhysd/actionlint`
- **Container-Image neu bauen:** `cd ~/projects/containers/<name> && ./mkimg`
- **Neues Gerät:** upstream und unverändert → in die `zyxel`-`DEVICES` aufnehmen;
  mit Source-Änderungen → eigene Voll-Build-Zeile in der `fullbuild`-Matrix —
  aus einem Fork-Branch (wie nbg7815) oder upstream + `patch:` (wie nr7101, wenn
  die Änderung klein ist und upstream gehen soll).
- **ccache/dl prüfen (Node):**
  `pct exec <ctid> -- du -sh /var/lib/docker/volumes/openwrt-{dl,ccache}/_data`
- **Alte Läufe** (vor der Kanal-Trennung) **nie** re-runnen — siehe gh-pages-Abschnitt.
