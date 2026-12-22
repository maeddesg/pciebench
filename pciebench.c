/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 *
 * pciebench — PCIe-Bandbreitentest für Linux (Vulkan)
 *
 * Funktioniert ähnlich wie der 3DMark "PCI Express Feature Test":
 * große Puffer werden per GPU-DMA (vkCmdCopyBuffer, bevorzugt auf der
 * dedizierten Transfer-/SDMA-Queue) zwischen System-RAM und VRAM
 * kopiert, die Bandbreite wird in GB/s (10^9 Byte/s) gemessen.
 *
 * Tests:
 *   h2d   Host -> GPU   (Upload, entspricht dem 3DMark-Wert)
 *   d2h   GPU  -> Host  (Readback)
 *   bidir beide Richtungen gleichzeitig auf zwei Queues
 *   rebar CPU schreibt/liest direkt ins VRAM über die BAR (Resizable BAR / SAM)
 *
 * Zusätzlich wird der PCIe-Pfad Root Port -> GPU aus sysfs gelesen,
 * einmal im Leerlauf und einmal unter Last (Link-Speed ist dynamisch).
 *
 * Build:  gcc -O2 -std=gnu11 -Wall -o pciebench pciebench.c -lvulkan -lm
 */

#define _GNU_SOURCE
#include <vulkan/vulkan.h>

#include <getopt.h>
#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PCIEBENCH_VERSION "0.1.0"

#define VK_CHECK(x)                                                            \
    do {                                                                       \
        VkResult r_ = (x);                                                     \
        if (r_ != VK_SUCCESS) {                                                \
            fprintf(stderr, "Vulkan-Fehler %d bei %s (%s:%d)\n", (int)r_, #x,  \
                    __FILE__, __LINE__);                                       \
            exit(1);                                                           \
        }                                                                      \
    } while (0)

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/* ------------------------------------------------------------------ */
/* Optionen                                                            */
/* ------------------------------------------------------------------ */

typedef enum { Q_AUTO, Q_TRANSFER, Q_COMPUTE, Q_GRAPHICS } QueuePref;
enum { T_H2D = 1, T_D2H = 2, T_BIDIR = 4, T_REBAR = 8 };

static struct {
    uint64_t size_mib;
    uint32_t reps;
    double duration;
    double warmup;
    int device;
    QueuePref qpref;
    unsigned tests;
    bool json;
    bool list;
} opt = {256, 8, 8.0, 2.0, -1, Q_AUTO, T_H2D | T_D2H | T_BIDIR | T_REBAR, false, false};

/* ------------------------------------------------------------------ */
/* PCIe-Link aus sysfs                                                 */
/* ------------------------------------------------------------------ */

#define MAX_CHAIN 16

typedef struct {
    char bdf[32];
    char path[PATH_MAX];
    double gts, max_gts;
    int width, max_width;
    bool valid;
} PciNode;

typedef struct {
    PciNode n[MAX_CHAIN];
    int count;
} PciChain;

static bool read_str(const char *dir, const char *file, char *out, size_t n)
{
    char p[PATH_MAX + 64];
    snprintf(p, sizeof p, "%s/%s", dir, file);
    FILE *f = fopen(p, "r");
    if (!f)
        return false;
    bool ok = fgets(out, (int)n, f) != NULL;
    fclose(f);
    if (ok)
        out[strcspn(out, "\n")] = 0;
    return ok;
}

/* "32.0 GT/s PCIe" -> 32.0, "Unknown" -> 0 */
static double parse_gts(const char *s)
{
    char *e;
    double v = strtod(s, &e);
    return e == s ? 0.0 : v;
}

static void read_link(PciNode *nd)
{
    char b[64];
    nd->valid = false;
    nd->gts = nd->max_gts = 0;
    nd->width = nd->max_width = 0;
    if (read_str(nd->path, "current_link_speed", b, sizeof b))
        nd->gts = parse_gts(b);
    if (read_str(nd->path, "current_link_width", b, sizeof b))
        nd->width = atoi(b);
    if (read_str(nd->path, "max_link_speed", b, sizeof b))
        nd->max_gts = parse_gts(b);
    if (read_str(nd->path, "max_link_width", b, sizeof b))
        nd->max_width = atoi(b);
    nd->valid = nd->gts > 0 && nd->width > 0;
}

static bool is_bdf(const char *s)
{
    unsigned a, b, c, d;
    return strlen(s) == 12 && sscanf(s, "%4x:%2x:%2x.%1x", &a, &b, &c, &d) == 4;
}

/* Löst /sys/bus/pci/devices/BDF auf und sammelt alle PCI-Knoten im Pfad,
 * z. B. /sys/devices/pci0000:00/0000:00:01.1/0000:01:00.0/0000:02:00.0/0000:03:00.0
 * n[0] ist dann der Root Port der CPU. */
static void build_chain(PciChain *ch, uint32_t dom, uint32_t bus, uint32_t dev, uint32_t fn)
{
    char p[PATH_MAX], real[PATH_MAX], tmp[PATH_MAX], acc[PATH_MAX] = "";
    ch->count = 0;
    snprintf(p, sizeof p, "/sys/bus/pci/devices/%04x:%02x:%02x.%x", dom, bus, dev, fn);
    if (!realpath(p, real))
        return;
    snprintf(tmp, sizeof tmp, "%s", real);
    char *save = NULL;
    for (char *tok = strtok_r(tmp, "/", &save); tok; tok = strtok_r(NULL, "/", &save)) {
        size_t l = strlen(acc);
        if (l + strlen(tok) + 2 >= sizeof acc)
            break;
        acc[l] = '/';
        strcpy(acc + l + 1, tok);
        if (is_bdf(tok) && ch->count < MAX_CHAIN) {
            PciNode *nd = &ch->n[ch->count++];
            snprintf(nd->bdf, sizeof nd->bdf, "%s", tok);
            snprintf(nd->path, sizeof nd->path, "%s", acc);
            read_link(nd);
        }
    }
}

static void refresh_chain(PciChain *ch)
{
    for (int i = 0; i < ch->count; i++)
        read_link(&ch->n[i]);
}

/* Theoretische Nutzbandbreite pro Richtung in GB/s (nur Leitungscodierung,
 * ohne TLP-/DLLP-Overhead; real erreichbar sind typ. 80–90 % davon). */
static double link_gbs(double gts, int width)
{
    double enc = gts <= 5.0 ? 8.0 / 10.0 : (gts <= 32.0 ? 128.0 / 130.0 : 242.0 / 256.0);
    return gts * width * enc / 8.0;
}

static int pcie_gen(double gts)
{
    if (gts < 3) return 1;
    if (gts < 6) return 2;
    if (gts < 10) return 3;
    if (gts < 20) return 4;
    if (gts < 40) return 5;
    return 6;
}

/* ------------------------------------------------------------------ */
/* Vulkan-Kontext                                                      */
/* ------------------------------------------------------------------ */

typedef struct {
    uint32_t fam, idx;
    const char *kind;
    VkQueue q;
    VkCommandPool pool;
    VkCommandBuffer cb;
    VkFence fence;
    VkQueryPool qp;
    bool ts;
    uint64_t ts_mask;
} QueueCtx;

typedef struct {
    VkBuffer buf;
    VkDeviceMemory mem;
    void *map;
    VkDeviceSize size;
    int type;
} Buf;

typedef struct {
    VkInstance inst;
    VkPhysicalDevice pd;
    VkDevice dev;
    VkPhysicalDeviceProperties props;
    VkPhysicalDeviceMemoryProperties mp;
    char driver_name[VK_MAX_DRIVER_NAME_SIZE];
    char driver_info[VK_MAX_DRIVER_INFO_SIZE];
    bool have_pci;
    uint32_t pci_dom, pci_bus, pci_dev, pci_fn;
    QueueCtx qs[2];
    int nq;
    uint32_t fams[2];
    uint32_t nfam;
    bool host_reset;
    PciChain chain_idle, chain_load;
    bool chain_load_valid;
} Ctx;

static const char *type_name(VkPhysicalDeviceType t)
{
    switch (t) {
    case VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU: return "diskret";
    case VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU: return "integriert";
    case VK_PHYSICAL_DEVICE_TYPE_VIRTUAL_GPU: return "virtuell";
    case VK_PHYSICAL_DEVICE_TYPE_CPU: return "CPU (Software)";
    default: return "andere";
    }
}

/* 0 = reine Transfer-Familie (SDMA), 1 = reine Compute-Familie, 2 = Graphics */
static int fam_rank(VkQueueFlags f)
{
    if (f & VK_QUEUE_GRAPHICS_BIT) return 2;
    if (f & VK_QUEUE_COMPUTE_BIT) return 1;
    if (f & VK_QUEUE_TRANSFER_BIT) return 0;
    return -1;
}

static const char *rank_name(int r)
{
    return r == 0 ? "transfer" : r == 1 ? "compute" : r == 2 ? "graphics" : "?";
}

static bool has_dev_ext(VkPhysicalDevice pd, const char *name)
{
    uint32_t n = 0;
    vkEnumerateDeviceExtensionProperties(pd, NULL, &n, NULL);
    VkExtensionProperties *e = calloc(n ? n : 1, sizeof *e);
    vkEnumerateDeviceExtensionProperties(pd, NULL, &n, e);
    bool found = false;
    for (uint32_t i = 0; i < n && !found; i++)
        found = strcmp(e[i].extensionName, name) == 0;
    free(e);
    return found;
}

static void query_device_info(Ctx *c, VkPhysicalDevice pd)
{
    VkPhysicalDevicePCIBusInfoPropertiesEXT pci = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PCI_BUS_INFO_PROPERTIES_EXT};
    VkPhysicalDeviceDriverProperties drv = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
                                      .pNext = &drv};
    c->have_pci = has_dev_ext(pd, VK_EXT_PCI_BUS_INFO_EXTENSION_NAME);
    if (c->have_pci)
        drv.pNext = &pci;
    vkGetPhysicalDeviceProperties2(pd, &p2);
    c->props = p2.properties;
    snprintf(c->driver_name, sizeof c->driver_name, "%s", drv.driverName);
    snprintf(c->driver_info, sizeof c->driver_info, "%s", drv.driverInfo);
    if (c->have_pci) {
        c->pci_dom = pci.pciDomain;
        c->pci_bus = pci.pciBus;
        c->pci_dev = pci.pciDevice;
        c->pci_fn = pci.pciFunction;
    }
}

static void create_instance(Ctx *c)
{
    uint32_t ver = 0;
    vkEnumerateInstanceVersion(&ver);
    if (ver < VK_API_VERSION_1_2) {
        fprintf(stderr, "Vulkan-Loader zu alt (benötigt 1.2+)\n");
        exit(1);
    }
    VkApplicationInfo ai = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
                            .pApplicationName = "pciebench",
                            .applicationVersion = 1,
                            .apiVersion = VK_API_VERSION_1_2};
    VkInstanceCreateInfo ci = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
                               .pApplicationInfo = &ai};
    VK_CHECK(vkCreateInstance(&ci, NULL, &c->inst));
}

static void list_devices(Ctx *c)
{
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(c->inst, &n, NULL);
    VkPhysicalDevice *pds = calloc(n ? n : 1, sizeof *pds);
    vkEnumeratePhysicalDevices(c->inst, &n, pds);
    for (uint32_t i = 0; i < n; i++) {
        Ctx t = {0};
        query_device_info(&t, pds[i]);
        printf("[%u] %s (%s, %s)", i, t.props.deviceName, type_name(t.props.deviceType),
               t.driver_name);
        if (t.have_pci)
            printf("  PCI %04x:%02x:%02x.%x", t.pci_dom, t.pci_bus, t.pci_dev, t.pci_fn);
        printf("\n");
    }
    free(pds);
}

static void pick_device(Ctx *c)
{
    uint32_t n = 0;
    vkEnumeratePhysicalDevices(c->inst, &n, NULL);
    if (n == 0) {
        fprintf(stderr, "Keine Vulkan-Geräte gefunden\n");
        exit(1);
    }
    VkPhysicalDevice *pds = calloc(n, sizeof *pds);
    vkEnumeratePhysicalDevices(c->inst, &n, pds);
    int sel = -1;
    if (opt.device >= 0) {
        if ((uint32_t)opt.device >= n) {
            fprintf(stderr, "Gerät %d existiert nicht (siehe --list)\n", opt.device);
            exit(1);
        }
        sel = opt.device;
    } else {
        for (uint32_t i = 0; i < n && sel < 0; i++) {
            VkPhysicalDeviceProperties p;
            vkGetPhysicalDeviceProperties(pds[i], &p);
            if (p.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU)
                sel = (int)i;
        }
        if (sel < 0)
            sel = 0;
    }
    c->pd = pds[sel];
    free(pds);
    query_device_info(c, c->pd);
    if (c->props.apiVersion < VK_API_VERSION_1_2) {
        fprintf(stderr, "Gerät unterstützt kein Vulkan 1.2\n");
        exit(1);
    }
    vkGetPhysicalDeviceMemoryProperties(c->pd, &c->mp);
    if (c->have_pci)
        build_chain(&c->chain_idle, c->pci_dom, c->pci_bus, c->pci_dev, c->pci_fn);
}

static void create_device(Ctx *c)
{
    uint32_t nf = 0;
    vkGetPhysicalDeviceQueueFamilyProperties(c->pd, &nf, NULL);
    VkQueueFamilyProperties *qf = calloc(nf, sizeof *qf);
    vkGetPhysicalDeviceQueueFamilyProperties(c->pd, &nf, qf);

    int order[3], no = 0;
    switch (opt.qpref) {
    case Q_TRANSFER: order[no++] = 0; break;
    case Q_COMPUTE: order[no++] = 1; break;
    case Q_GRAPHICS: order[no++] = 2; break;
    default: order[no++] = 0; order[no++] = 1; order[no++] = 2; break;
    }

    /* Bis zu zwei Queues wählen (zweite nur für den bidirektionalen Test) */
    c->nq = 0;
    for (int o = 0; o < no && c->nq < 2; o++)
        for (uint32_t f = 0; f < nf && c->nq < 2; f++) {
            if (fam_rank(qf[f].queueFlags) != order[o])
                continue;
            for (uint32_t i = 0; i < qf[f].queueCount && i < 2 && c->nq < 2; i++) {
                QueueCtx *q = &c->qs[c->nq++];
                q->fam = f;
                q->idx = i;
                q->kind = rank_name(order[o]);
                uint32_t bits = qf[f].timestampValidBits;
                q->ts = bits > 0;
                q->ts_mask = bits >= 64 ? UINT64_MAX : ((1ULL << bits) - 1);
            }
        }
    if (c->nq == 0) {
        fprintf(stderr, "Keine passende Queue-Familie gefunden (--queue prüfen)\n");
        exit(1);
    }

    /* hostQueryReset (Vulkan 1.2) für Timestamps auch auf Transfer-Queues */
    VkPhysicalDeviceVulkan12Features f12 = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES};
    VkPhysicalDeviceFeatures2 f2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
                                    .pNext = &f12};
    vkGetPhysicalDeviceFeatures2(c->pd, &f2);
    c->host_reset = f12.hostQueryReset;
    VkPhysicalDeviceVulkan12Features en12 = {
        .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
        .hostQueryReset = c->host_reset};

    float prio[2] = {1.0f, 1.0f};
    VkDeviceQueueCreateInfo qci[2];
    uint32_t nqci = 0;
    c->nfam = 0;
    for (int i = 0; i < c->nq; i++) {
        uint32_t fam = c->qs[i].fam;
        uint32_t k;
        for (k = 0; k < nqci; k++)
            if (qci[k].queueFamilyIndex == fam)
                break;
        if (k == nqci) {
            qci[nqci++] = (VkDeviceQueueCreateInfo){
                .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
                .queueFamilyIndex = fam,
                .queueCount = 0,
                .pQueuePriorities = prio};
            c->fams[c->nfam++] = fam;
        }
        if (c->qs[i].idx + 1 > qci[k].queueCount)
            qci[k].queueCount = c->qs[i].idx + 1;
    }

    VkDeviceCreateInfo dci = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
                              .pNext = &en12,
                              .queueCreateInfoCount = nqci,
                              .pQueueCreateInfos = qci};
    VK_CHECK(vkCreateDevice(c->pd, &dci, NULL, &c->dev));

    for (int i = 0; i < c->nq; i++) {
        QueueCtx *q = &c->qs[i];
        vkGetDeviceQueue(c->dev, q->fam, q->idx, &q->q);
        VkCommandPoolCreateInfo pci = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
                                       .queueFamilyIndex = q->fam};
        VK_CHECK(vkCreateCommandPool(c->dev, &pci, NULL, &q->pool));
        VkCommandBufferAllocateInfo cai = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
                                           .commandPool = q->pool,
                                           .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
                                           .commandBufferCount = 1};
        VK_CHECK(vkAllocateCommandBuffers(c->dev, &cai, &q->cb));
        VkFenceCreateInfo fci = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
        VK_CHECK(vkCreateFence(c->dev, &fci, NULL, &q->fence));
        q->ts = q->ts && c->host_reset && c->props.limits.timestampPeriod > 0;
        if (q->ts) {
            VkQueryPoolCreateInfo qpi = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
                                         .queryType = VK_QUERY_TYPE_TIMESTAMP,
                                         .queryCount = 2};
            VK_CHECK(vkCreateQueryPool(c->dev, &qpi, NULL, &q->qp));
        }
    }
    free(qf);
}

/* ------------------------------------------------------------------ */
/* Speicher                                                            */
/* ------------------------------------------------------------------ */

static int find_mem(const VkPhysicalDeviceMemoryProperties *mp, uint32_t bits,
                    VkMemoryPropertyFlags req, VkMemoryPropertyFlags pref,
                    VkMemoryPropertyFlags hard_avoid, VkMemoryPropertyFlags soft_avoid)
{
    int best = -1, best_score = INT_MIN;
    for (uint32_t i = 0; i < mp->memoryTypeCount; i++) {
        if (!(bits & (1u << i)))
            continue;
        VkMemoryPropertyFlags f = mp->memoryTypes[i].propertyFlags;
        if ((f & req) != req)
            continue;
        if (f & (VK_MEMORY_PROPERTY_DEVICE_COHERENT_BIT_AMD | VK_MEMORY_PROPERTY_DEVICE_UNCACHED_BIT_AMD |
                 VK_MEMORY_PROPERTY_PROTECTED_BIT))
            continue;
        int s = 100 - 10 * __builtin_popcount(f & hard_avoid) -
                2 * __builtin_popcount(f & soft_avoid) + __builtin_popcount(f & pref);
        if (s > best_score) {
            best_score = s;
            best = (int)i;
        }
    }
    return best;
}

static void flags_str(VkMemoryPropertyFlags f, char *out, size_t n)
{
    snprintf(out, n, "%s%s%s%s", (f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) ? "DEVICE_LOCAL " : "",
             (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT) ? "HOST_VISIBLE " : "",
             (f & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT) ? "HOST_COHERENT " : "",
             (f & VK_MEMORY_PROPERTY_HOST_CACHED_BIT) ? "HOST_CACHED" : "UNCACHED/WC");
}

static void make_buf(Ctx *c, Buf *b, VkDeviceSize size, VkMemoryPropertyFlags req,
                     VkMemoryPropertyFlags pref, VkMemoryPropertyFlags hard_avoid,
                     VkMemoryPropertyFlags soft_avoid, const char *what)
{
    memset(b, 0, sizeof *b);
    b->size = size;
    VkBufferCreateInfo bci = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
                              .size = size,
                              .usage = VK_BUFFER_USAGE_TRANSFER_SRC_BIT |
                                       VK_BUFFER_USAGE_TRANSFER_DST_BIT,
                              .sharingMode = c->nfam > 1 ? VK_SHARING_MODE_CONCURRENT
                                                         : VK_SHARING_MODE_EXCLUSIVE,
                              .queueFamilyIndexCount = c->nfam > 1 ? c->nfam : 0,
                              .pQueueFamilyIndices = c->nfam > 1 ? c->fams : NULL};
    VK_CHECK(vkCreateBuffer(c->dev, &bci, NULL, &b->buf));
    VkMemoryRequirements mr;
    vkGetBufferMemoryRequirements(c->dev, b->buf, &mr);
    b->type = find_mem(&c->mp, mr.memoryTypeBits, req, pref, hard_avoid, soft_avoid);
    if (b->type < 0) {
        fprintf(stderr, "Kein passender Speichertyp für %s\n", what);
        exit(1);
    }
    VkMemoryAllocateInfo mai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
                                .allocationSize = mr.size,
                                .memoryTypeIndex = (uint32_t)b->type};
    VkResult r = vkAllocateMemory(c->dev, &mai, NULL, &b->mem);
    if (r != VK_SUCCESS) {
        fprintf(stderr, "Allokation von %llu MiB für %s fehlgeschlagen (Vulkan %d) — --size verkleinern\n",
                (unsigned long long)(size >> 20), what, (int)r);
        exit(1);
    }
    VK_CHECK(vkBindBufferMemory(c->dev, b->buf, b->mem, 0));
    if (c->mp.memoryTypes[b->type].propertyFlags & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)
        VK_CHECK(vkMapMemory(c->dev, b->mem, 0, VK_WHOLE_SIZE, 0, &b->map));
}

static void free_buf(Ctx *c, Buf *b)
{
    if (b->map)
        vkUnmapMemory(c->dev, b->mem);
    vkDestroyBuffer(c->dev, b->buf, NULL);
    vkFreeMemory(c->dev, b->mem, NULL);
}

/* ------------------------------------------------------------------ */
/* Kommandos                                                           */
/* ------------------------------------------------------------------ */

static void begin_cb(Ctx *c, QueueCtx *q)
{
    VK_CHECK(vkResetCommandPool(c->dev, q->pool, 0));
    VkCommandBufferBeginInfo bi = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    VK_CHECK(vkBeginCommandBuffer(q->cb, &bi));
    if (q->ts)
        vkCmdWriteTimestamp(q->cb, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, q->qp, 0);
}

static void end_cb(QueueCtx *q)
{
    if (q->ts)
        vkCmdWriteTimestamp(q->cb, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, q->qp, 1);
    VK_CHECK(vkEndCommandBuffer(q->cb));
}

static void cmd_copies(QueueCtx *q, VkBuffer src, VkBuffer dst, VkDeviceSize size, uint32_t reps)
{
    VkBufferCopy rg = {0, 0, size};
    for (uint32_t r = 0; r < reps; r++) {
        vkCmdCopyBuffer(q->cb, src, dst, 1, &rg);
        if (r + 1 < reps) {
            VkMemoryBarrier mb = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                                  .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                                  .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT};
            vkCmdPipelineBarrier(q->cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                 VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
        }
    }
}

static void record(Ctx *c, QueueCtx *q, VkBuffer src, VkBuffer dst, VkDeviceSize size, uint32_t reps)
{
    begin_cb(c, q);
    cmd_copies(q, src, dst, size, reps);
    end_cb(q);
}

static void submit(Ctx *c, QueueCtx *q)
{
    if (q->ts)
        vkResetQueryPool(c->dev, q->qp, 0, 2);
    VK_CHECK(vkResetFences(c->dev, 1, &q->fence));
    VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO,
                       .commandBufferCount = 1,
                       .pCommandBuffers = &q->cb};
    VK_CHECK(vkQueueSubmit(q->q, 1, &si, q->fence));
}

static void wait_q(Ctx *c, QueueCtx *q)
{
    VK_CHECK(vkWaitForFences(c->dev, 1, &q->fence, VK_TRUE, UINT64_MAX));
}

static double gpu_seconds(Ctx *c, QueueCtx *q)
{
    if (!q->ts)
        return -1;
    uint64_t t[2];
    if (vkGetQueryPoolResults(c->dev, q->qp, 0, 2, sizeof t, t, sizeof(uint64_t),
                              VK_QUERY_RESULT_64_BIT) != VK_SUCCESS)
        return -1;
    uint64_t d = (t[1] - t[0]) & q->ts_mask;
    return (double)d * c->props.limits.timestampPeriod * 1e-9;
}

/* ------------------------------------------------------------------ */
/* Statistik                                                           */
/* ------------------------------------------------------------------ */

typedef struct {
    double *v;
    int n, cap;
} Samples;

static void push(Samples *s, double x)
{
    if (s->n == s->cap) {
        s->cap = s->cap ? s->cap * 2 : 64;
        s->v = realloc(s->v, (size_t)s->cap * sizeof *s->v);
    }
    s->v[s->n++] = x;
}

static int cmp_d(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

typedef struct {
    const char *id, *name;
    bool done, skipped;
    const char *note;
    int n;
    double mean, median, min, max, sd;
    const char *timer;
    double link_gts;
    int link_w;
    double theo;
    /* bidir: Einzelrichtungen */
    double part_a, part_b;
} Result;

static void finish(Result *R, Samples *s)
{
    R->n = s->n;
    if (s->n == 0)
        return;
    qsort(s->v, (size_t)s->n, sizeof *s->v, cmp_d);
    double sum = 0;
    for (int i = 0; i < s->n; i++)
        sum += s->v[i];
    R->mean = sum / s->n;
    R->median = s->n % 2 ? s->v[s->n / 2] : 0.5 * (s->v[s->n / 2 - 1] + s->v[s->n / 2]);
    R->min = s->v[0];
    R->max = s->v[s->n - 1];
    double var = 0;
    for (int i = 0; i < s->n; i++)
        var += (s->v[i] - R->mean) * (s->v[i] - R->mean);
    R->sd = s->n > 1 ? sqrt(var / (s->n - 1)) : 0;
    R->done = true;
}

static void sample_link(Ctx *c, Result *R)
{
    if (c->chain_idle.count == 0)
        return;
    PciChain ch = c->chain_idle;
    refresh_chain(&ch);
    if (!c->chain_load_valid) {
        c->chain_load = ch;
        c->chain_load_valid = true;
    }
    if (ch.n[0].valid) {
        R->link_gts = ch.n[0].gts;
        R->link_w = ch.n[0].width;
        R->theo = link_gbs(R->link_gts, R->link_w);
    }
}

static void progress(const char *name, double t, double cur)
{
    if (!isatty(2) || opt.json)
        return;
    fprintf(stderr, "\r  %-26s %5.1f s   aktuell %7.2f GB/s   ", name, t, cur);
    fflush(stderr);
}

static void progress_done(void)
{
    if (!isatty(2) || opt.json)
        return;
    fprintf(stderr, "\r%-80s\r", "");
    fflush(stderr);
}

/* ------------------------------------------------------------------ */
/* Tests                                                               */
/* ------------------------------------------------------------------ */

static void run_dir(Ctx *c, Result *R, VkBuffer src, VkBuffer dst, VkDeviceSize size)
{
    QueueCtx *q = &c->qs[0];
    record(c, q, src, dst, size, opt.reps);
    double bytes = (double)size * opt.reps;
    Samples s = {0};
    bool linkread = false;
    double t0 = now_s();
    R->timer = q->ts ? "GPU" : "Wanduhr";
    for (;;) {
        double ts = now_s();
        double el = ts - t0;
        if (el > opt.warmup + opt.duration)
            break;
        submit(c, q);
        if (!linkread && el >= opt.warmup) {
            sample_link(c, R); /* während die Kopie läuft */
            linkread = true;
        }
        wait_q(c, q);
        double te = now_s();
        double g = gpu_seconds(c, q);
        double gbs = bytes / (g > 0 ? g : te - ts) / 1e9;
        if (el >= opt.warmup)
            push(&s, gbs);
        progress(R->name, te - t0, gbs);
    }
    progress_done();
    finish(R, &s);
    free(s.v);
}

static void run_bidir(Ctx *c, Result *R, Buf *hsrc, Buf *ddst, Buf *dsrc, Buf *hdst, VkDeviceSize size)
{
    QueueCtx *a = &c->qs[0];
    QueueCtx *b = c->nq > 1 ? &c->qs[1] : NULL;
    double bytes1 = (double)size * opt.reps;
    if (b) {
        record(c, a, hsrc->buf, ddst->buf, size, opt.reps);
        record(c, b, dsrc->buf, hdst->buf, size, opt.reps);
        R->timer = "Wanduhr";
    } else {
        /* nur eine Queue: beide Richtungen in einem Command Buffer */
        begin_cb(c, a);
        VkBufferCopy rg = {0, 0, size};
        for (uint32_t r = 0; r < opt.reps; r++) {
            vkCmdCopyBuffer(a->cb, hsrc->buf, ddst->buf, 1, &rg);
            vkCmdCopyBuffer(a->cb, dsrc->buf, hdst->buf, 1, &rg);
            VkMemoryBarrier mb = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                                  .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                                  .dstAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT};
            if (r + 1 < opt.reps)
                vkCmdPipelineBarrier(a->cb, VK_PIPELINE_STAGE_TRANSFER_BIT,
                                     VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 1, &mb, 0, NULL, 0, NULL);
        }
        end_cb(a);
        R->timer = a->ts ? "GPU" : "Wanduhr";
        R->note = "nur eine Queue verfügbar";
    }
    Samples s = {0}, sa = {0}, sb = {0};
    bool linkread = false;
    double t0 = now_s();
    for (;;) {
        double ts = now_s();
        double el = ts - t0;
        if (el > opt.warmup + opt.duration)
            break;
        submit(c, a);
        if (b)
            submit(c, b);
        if (!linkread && el >= opt.warmup) {
            sample_link(c, R);
            linkread = true;
        }
        wait_q(c, a);
        if (b)
            wait_q(c, b);
        double te = now_s();
        double gbs;
        if (b) {
            gbs = 2 * bytes1 / (te - ts) / 1e9;
            double ga = gpu_seconds(c, a), gb = gpu_seconds(c, b);
            if (el >= opt.warmup) {
                if (ga > 0) push(&sa, bytes1 / ga / 1e9);
                if (gb > 0) push(&sb, bytes1 / gb / 1e9);
            }
        } else {
            double g = gpu_seconds(c, a);
            gbs = 2 * bytes1 / (g > 0 ? g : te - ts) / 1e9;
        }
        if (el >= opt.warmup)
            push(&s, gbs);
        progress(R->name, te - t0, gbs);
    }
    progress_done();
    finish(R, &s);
    if (R->theo > 0)
        R->theo *= 2; /* Vollduplex: beide Richtungen */
    Result ra = {0}, rb = {0};
    finish(&ra, &sa);
    finish(&rb, &sb);
    R->part_a = ra.mean;
    R->part_b = rb.mean;
    free(s.v);
    free(sa.v);
    free(sb.v);
}

static void cpu_fence(void)
{
#if defined(__x86_64__) || defined(__i386__)
    __builtin_ia32_sfence();
#else
    __sync_synchronize();
#endif
}

typedef struct {
    bool present;
    VkDeviceSize bar_heap, vram_heap;
    bool rebar;
    bool applicable; /* ReBAR nur bei diskreter GPU sinnvoll (iGPU/UMA: alles host-sichtbar) */
} BarInfo;

static BarInfo bar_info(Ctx *c)
{
    BarInfo bi = {0};
    bi.applicable = (c->props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU);
    for (uint32_t h = 0; h < c->mp.memoryHeapCount; h++)
        if ((c->mp.memoryHeaps[h].flags & VK_MEMORY_HEAP_DEVICE_LOCAL_BIT) &&
            c->mp.memoryHeaps[h].size > bi.vram_heap)
            bi.vram_heap = c->mp.memoryHeaps[h].size;
    for (uint32_t i = 0; i < c->mp.memoryTypeCount; i++) {
        VkMemoryPropertyFlags f = c->mp.memoryTypes[i].propertyFlags;
        if ((f & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) && (f & VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)) {
            VkDeviceSize hs = c->mp.memoryHeaps[c->mp.memoryTypes[i].heapIndex].size;
            if (hs > bi.bar_heap)
                bi.bar_heap = hs;
            bi.present = true;
        }
    }
    /* Aktiv, wenn das CPU-sichtbare VRAM-Fenster (fast) den größten DEVICE_LOCAL-Heap
       abdeckt (>= 90 %). Ohne ReBAR ist es klassisch ~256 MiB; die relative Schwelle ist
       robuster als eine feste MiB-Grenze. Nur bei diskreter GPU aussagekräftig. */
    bi.rebar = bi.applicable && bi.present && bi.vram_heap > 0 &&
               (double)bi.bar_heap >= 0.9 * (double)bi.vram_heap;
    return bi;
}

static void run_rebar(Ctx *c, Result *Rw, Result *Rr, VkDeviceSize size)
{
    BarInfo bi = bar_info(c);
    if (!bi.applicable) {
        Rw->skipped = Rr->skipped = true;
        Rw->note = Rr->note = "n/a (nicht-diskrete GPU, kein PCIe-ReBAR)";
        return;
    }
    if (!bi.present) {
        Rw->skipped = Rr->skipped = true;
        Rw->note = Rr->note = "keine CPU-sichtbare VRAM-Region";
        return;
    }
    VkDeviceSize sz = size;
    if (sz > bi.bar_heap / 2)
        sz = bi.bar_heap / 2;
    sz &= ~((VkDeviceSize)4095);
    Buf bar;
    make_buf(c, &bar, sz,
             VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT | VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
             VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, 0, 0, "BAR-Puffer");
    void *sys = aligned_alloc(4096, sz);
    if (!sys) {
        fprintf(stderr, "malloc fehlgeschlagen\n");
        exit(1);
    }
    memset(sys, 0x5a, sz);
    bool coherent = c->mp.memoryTypes[bar.type].propertyFlags & VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    VkMappedMemoryRange mr = {.sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
                              .memory = bar.mem, .size = VK_WHOLE_SIZE};

    /* CPU schreibt ins VRAM (Write-Combining, non-temporal Stores via memcpy) */
    Rw->timer = Rr->timer = "Wanduhr (CPU)";
    Samples s = {0};
    double t0 = now_s();
    bool linkread = false;
    double dur = opt.duration / 2 + opt.warmup / 2;
    for (;;) {
        double ts = now_s();
        double el = ts - t0;
        if (el > dur)
            break;
        if (!linkread && el >= opt.warmup / 2) {
            sample_link(c, Rw);
            linkread = true;
        }
        memcpy(bar.map, sys, sz);
        cpu_fence();
        if (!coherent)
            vkFlushMappedMemoryRanges(c->dev, 1, &mr);
        double te = now_s();
        double gbs = (double)sz / (te - ts) / 1e9;
        if (el >= opt.warmup / 2)
            push(&s, gbs);
        progress(Rw->name, te - t0, gbs);
    }
    progress_done();
    finish(Rw, &s);
    s.n = 0;

    /* CPU liest aus dem VRAM (uncached, erwartbar langsam) */
    VkDeviceSize rsz = sz > (64ULL << 20) ? (64ULL << 20) : sz;
    t0 = now_s();
    linkread = false;
    int it = 0;
    for (;;) {
        double ts = now_s();
        double el = ts - t0;
        if (el > 3.0 && it >= 2)
            break;
        if (!coherent)
            vkInvalidateMappedMemoryRanges(c->dev, 1, &mr);
        if (!linkread) {
            sample_link(c, Rr);
            linkread = true;
        }
        memcpy(sys, bar.map, rsz);
        double te = now_s();
        double gbs = (double)rsz / (te - ts) / 1e9;
        if (it++ > 0) /* erste Runde verwerfen */
            push(&s, gbs);
        progress(Rr->name, te - t0, gbs);
    }
    progress_done();
    finish(Rr, &s);
    free(s.v);
    free(sys);
    free_buf(c, &bar);
}

/* ------------------------------------------------------------------ */
/* Datenintegrität                                                     */
/* ------------------------------------------------------------------ */

static void fill_pattern(void *p, VkDeviceSize n)
{
    uint64_t *u = p, x = 0x9e3779b97f4a7c15ULL;
    for (VkDeviceSize i = 0; i < n / 8; i++) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        u[i] = x;
    }
}

static bool verify(Ctx *c, Buf *hsrc, Buf *ddst, Buf *dsrc, Buf *hdst, VkDeviceSize size)
{
    QueueCtx *q = &c->qs[0];
    memset(hdst->map, 0, size);
    begin_cb(c, q);
    VkBufferCopy rg = {0, 0, size};
    vkCmdCopyBuffer(q->cb, hsrc->buf, ddst->buf, 1, &rg);
    VkMemoryBarrier mb = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                          .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                          .dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT | VK_ACCESS_TRANSFER_WRITE_BIT};
    vkCmdPipelineBarrier(q->cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0,
                         1, &mb, 0, NULL, 0, NULL);
    vkCmdCopyBuffer(q->cb, ddst->buf, hdst->buf, 1, &rg);
    vkCmdCopyBuffer(q->cb, hsrc->buf, dsrc->buf, 1, &rg);
    VkMemoryBarrier hb = {.sType = VK_STRUCTURE_TYPE_MEMORY_BARRIER,
                          .srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT,
                          .dstAccessMask = VK_ACCESS_HOST_READ_BIT};
    vkCmdPipelineBarrier(q->cb, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_HOST_BIT, 0, 1,
                         &hb, 0, NULL, 0, NULL);
    end_cb(q);
    submit(c, q);
    wait_q(c, q);
    return memcmp(hsrc->map, hdst->map, size) == 0;
}

/* ------------------------------------------------------------------ */
/* Ausgabe                                                             */
/* ------------------------------------------------------------------ */

static void print_chain(const char *title, PciChain *ch)
{
    printf("%s\n", title);
    for (int i = 0; i < ch->count; i++) {
        PciNode *n = &ch->n[i];
        const char *tag = i == ch->count - 1 ? "  <- GPU"
                                             : (i == 0 ? "  <- Root Port (Slot-Link)" : "");
        if (n->valid)
            printf("  %s  Gen%d %5.1f GT/s x%-2d  (max Gen%d %4.1f GT/s x%d)%s\n", n->bdf,
                   pcie_gen(n->gts), n->gts, n->width, pcie_gen(n->max_gts), n->max_gts,
                   n->max_width, tag);
        else
            printf("  %s  (kein Link-Status)%s\n", n->bdf, tag);
    }
}

static void print_result(Result *R)
{
    if (R->skipped) {
        printf("  %-26s übersprungen: %s\n", R->name, R->note ? R->note : "");
        return;
    }
    if (!R->done)
        return;
    printf("  %-26s %7.2f  %7.2f  %7.2f  %7.2f  %5.2f  %4d  ", R->name, R->mean, R->median,
           R->min, R->max, R->sd, R->n);
    if (R->theo > 0 && strcmp(R->id, "rebar_read") != 0)
        printf("%6.1f  %5.1f %%", R->theo, 100.0 * R->mean / R->theo);
    else
        printf("%6s  %7s", "-", "-");
    printf("  %s\n", R->timer);
    if (R->part_a > 0 || R->part_b > 0)
        printf("  %-26s davon Upload %.2f GB/s, Readback %.2f GB/s (GPU-Zeit je Queue)\n", "",
               R->part_a, R->part_b);
    if (R->note && R->done)
        printf("  %-26s Hinweis: %s\n", "", R->note);
}

static void json_str(const char *s)
{
    putchar('"');
    for (; *s; s++) {
        if (*s == '"' || *s == '\\')
            putchar('\\');
        if ((unsigned char)*s < 0x20)
            continue;
        putchar(*s);
    }
    putchar('"');
}

static void print_json(Ctx *c, Result *res, int nres, bool ok, BarInfo bi)
{
    printf("{\n  \"tool\": \"pciebench\", \"version\": \"%s\",\n  \"gpu\": ", PCIEBENCH_VERSION);
    json_str(c->props.deviceName);
    printf(", \"driver\": ");
    json_str(c->driver_name);
    printf(", \"driver_info\": ");
    json_str(c->driver_info);
    if (c->have_pci)
        printf(",\n  \"pci\": \"%04x:%02x:%02x.%x\"", c->pci_dom, c->pci_bus, c->pci_dev, c->pci_fn);
    printf(",\n  \"size_mib\": %llu, \"reps\": %u, \"duration_s\": %.1f, \"warmup_s\": %.1f,\n",
           (unsigned long long)opt.size_mib, opt.reps, opt.duration, opt.warmup);
    printf("  \"queues\": [");
    for (int i = 0; i < c->nq; i++)
        printf("%s{\"family\": %u, \"index\": %u, \"kind\": \"%s\", \"gpu_timestamps\": %s}",
               i ? ", " : "", c->qs[i].fam, c->qs[i].idx, c->qs[i].kind,
               c->qs[i].ts ? "true" : "false");
    printf("],\n  \"rebar\": {\"applicable\": %s, \"bar_heap_mib\": %llu, \"vram_heap_mib\": %llu, \"active\": %s},\n",
           bi.applicable ? "true" : "false",
           (unsigned long long)(bi.bar_heap >> 20), (unsigned long long)(bi.vram_heap >> 20),
           bi.applicable ? (bi.rebar ? "true" : "false") : "null");
    printf("  \"integrity_ok\": %s,\n", ok ? "true" : "false");
    PciChain *chs[2] = {&c->chain_idle, c->chain_load_valid ? &c->chain_load : NULL};
    const char *chn[2] = {"pcie_chain_idle", "pcie_chain_load"};
    for (int k = 0; k < 2; k++) {
        if (!chs[k])
            continue;
        printf("  \"%s\": [", chn[k]);
        for (int i = 0; i < chs[k]->count; i++) {
            PciNode *n = &chs[k]->n[i];
            printf("%s{\"bdf\": \"%s\", \"gts\": %.1f, \"width\": %d, \"max_gts\": %.1f, \"max_width\": %d}",
                   i ? ", " : "", n->bdf, n->gts, n->width, n->max_gts, n->max_width);
        }
        printf("],\n");
    }
    printf("  \"results\": [\n");
    int first = 1;
    for (int i = 0; i < nres; i++) {
        Result *R = &res[i];
        if (!R->done && !R->skipped)
            continue;
        printf("%s    {\"test\": \"%s\", ", first ? "" : ",\n", R->id);
        first = 0;
        if (R->skipped) {
            printf("\"skipped\": true}");
            continue;
        }
        printf("\"mean_gbs\": %.3f, \"median_gbs\": %.3f, \"min_gbs\": %.3f, \"max_gbs\": %.3f, "
               "\"stdev\": %.3f, \"samples\": %d, \"timer\": \"%s\", \"link_gts\": %.1f, "
               "\"link_width\": %d, \"theoretical_gbs\": %.2f",
               R->mean, R->median, R->min, R->max, R->sd, R->n, R->timer, R->link_gts, R->link_w,
               R->theo);
        if (R->part_a > 0 || R->part_b > 0)
            printf(", \"upload_gbs\": %.3f, \"readback_gbs\": %.3f", R->part_a, R->part_b);
        printf("}");
    }
    printf("\n  ]\n}\n");
}

/* ------------------------------------------------------------------ */
/* main                                                                */
/* ------------------------------------------------------------------ */

static void usage(const char *p)
{
    printf("pciebench %s — PCIe-Bandbreitentest (ähnlich 3DMark PCI Express Feature Test)\n\n"
           "Aufruf: %s [Optionen]\n\n"
           "  -s, --size MIB       Puffergröße pro Kopie in MiB (Standard 256)\n"
           "  -r, --reps N         Kopien pro Submit (Standard 8)\n"
           "  -d, --duration SEK   Messdauer pro Test (Standard 8)\n"
           "  -w, --warmup SEK     Aufwärmphase pro Test, wird verworfen (Standard 2)\n"
           "  -t, --tests LISTE    h2d,d2h,bidir,rebar oder all (Standard all)\n"
           "  -q, --queue ART      auto|transfer|compute|graphics (Standard auto)\n"
           "  -g, --device IDX     Vulkan-Gerät wählen (Standard: erste diskrete GPU)\n"
           "  -l, --list           Vulkan-Geräte auflisten\n"
           "  -j, --json           Ergebnis als JSON ausgeben\n"
           "  -h, --help           diese Hilfe\n\n"
           "Einheit: GB/s = 10^9 Byte/s (wie 3DMark).\n",
           PCIEBENCH_VERSION, p);
}

static unsigned parse_tests(const char *s)
{
    unsigned m = 0;
    char buf[128];
    snprintf(buf, sizeof buf, "%s", s);
    char *save = NULL;
    for (char *t = strtok_r(buf, ",", &save); t; t = strtok_r(NULL, ",", &save)) {
        if (!strcmp(t, "h2d")) m |= T_H2D;
        else if (!strcmp(t, "d2h")) m |= T_D2H;
        else if (!strcmp(t, "bidir")) m |= T_BIDIR;
        else if (!strcmp(t, "rebar")) m |= T_REBAR;
        else if (!strcmp(t, "all")) m |= T_H2D | T_D2H | T_BIDIR | T_REBAR;
        else {
            fprintf(stderr, "Unbekannter Test: %s\n", t);
            exit(2);
        }
    }
    return m;
}

int main(int argc, char **argv)
{
    static struct option lo[] = {{"size", 1, 0, 's'},     {"reps", 1, 0, 'r'},
                                 {"duration", 1, 0, 'd'}, {"warmup", 1, 0, 'w'},
                                 {"tests", 1, 0, 't'},    {"queue", 1, 0, 'q'},
                                 {"device", 1, 0, 'g'},   {"list", 0, 0, 'l'},
                                 {"json", 0, 0, 'j'},     {"help", 0, 0, 'h'},
                                 {0, 0, 0, 0}};
    int ch;
    while ((ch = getopt_long(argc, argv, "s:r:d:w:t:q:g:ljh", lo, NULL)) != -1) {
        switch (ch) {
        case 's': opt.size_mib = strtoull(optarg, NULL, 10); break;
        case 'r': opt.reps = (uint32_t)strtoul(optarg, NULL, 10); break;
        case 'd': opt.duration = atof(optarg); break;
        case 'w': opt.warmup = atof(optarg); break;
        case 't': opt.tests = parse_tests(optarg); break;
        case 'q':
            if (!strcmp(optarg, "transfer")) opt.qpref = Q_TRANSFER;
            else if (!strcmp(optarg, "compute")) opt.qpref = Q_COMPUTE;
            else if (!strcmp(optarg, "graphics")) opt.qpref = Q_GRAPHICS;
            else if (!strcmp(optarg, "auto")) opt.qpref = Q_AUTO;
            else { fprintf(stderr, "Unbekannte Queue-Art: %s\n", optarg); return 2; }
            break;
        case 'g': opt.device = atoi(optarg); break;
        case 'l': opt.list = true; break;
        case 'j': opt.json = true; break;
        case 'h': usage(argv[0]); return 0;
        default: usage(argv[0]); return 2;
        }
    }
    if (opt.size_mib < 1 || opt.reps < 1 || opt.duration <= 0 || opt.warmup < 0) {
        fprintf(stderr, "Ungültige Parameter\n");
        return 2;
    }

    Ctx c = {0};
    create_instance(&c);
    if (opt.list) {
        list_devices(&c);
        return 0;
    }
    pick_device(&c);
    create_device(&c);

    VkDeviceSize size = (VkDeviceSize)opt.size_mib << 20;
    BarInfo bi = bar_info(&c);

    if (!opt.json) {
        printf("pciebench %s — PCIe-Bandbreitentest (ähnlich 3DMark PCI Express Feature Test)\n\n",
               PCIEBENCH_VERSION);
        printf("GPU:      %s [%s]\n", c.props.deviceName, type_name(c.props.deviceType));
        printf("Treiber:  %s — %s\n", c.driver_name, c.driver_info);
        if (c.have_pci)
            printf("PCI:      %04x:%02x:%02x.%x\n", c.pci_dom, c.pci_bus, c.pci_dev, c.pci_fn);
        printf("Queues:  ");
        for (int i = 0; i < c.nq; i++)
            printf(" Q%d = Familie %u (%s) #%u%s", i, c.qs[i].fam, c.qs[i].kind, c.qs[i].idx,
                   i + 1 < c.nq ? "," : "");
        printf("\nZeitmessung: %s\n", c.qs[0].ts ? "GPU-Timestamps" : "Wanduhr (keine GPU-Timestamps)");
        printf("ReBAR:    %s (CPU-sichtbares VRAM %llu MiB von %llu MiB)\n",
               !bi.applicable ? "n/a (nicht-diskrete GPU)"
                              : (bi.rebar ? "aktiv" : (bi.present ? "inaktiv" : "nicht vorhanden")),
               (unsigned long long)(bi.bar_heap >> 20), (unsigned long long)(bi.vram_heap >> 20));
        printf("Last:     %llu MiB x %u Kopien = %.2f GiB pro Submit, %.0f s Messung + %.0f s Warm-up je Test\n\n",
               (unsigned long long)opt.size_mib, opt.reps, (double)size * opt.reps / (1 << 30),
               opt.duration, opt.warmup);
        if (c.chain_idle.count)
            print_chain("PCIe-Pfad im Leerlauf (Root Port -> GPU):", &c.chain_idle);
        else
            printf("PCIe-Pfad: nicht ermittelbar (kein VK_EXT_pci_bus_info oder kein sysfs)\n");
        printf("\n");
        fflush(stdout);
    }

    /* Puffer: Upload wie D3D12 UPLOAD-Heap (WC, uncached), Readback wie READBACK-Heap (cached) */
    Buf hsrc, hdst, ddst, dsrc;
    VkMemoryPropertyFlags HV = VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
    make_buf(&c, &hsrc, size, HV, 0, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT,
             VK_MEMORY_PROPERTY_HOST_CACHED_BIT, "Host-Quelle");
    make_buf(&c, &hdst, size, HV, VK_MEMORY_PROPERTY_HOST_CACHED_BIT,
             VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0, "Host-Ziel");
    make_buf(&c, &ddst, size, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0,
             VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, 0, "VRAM-Ziel");
    make_buf(&c, &dsrc, size, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT, 0,
             VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT, 0, "VRAM-Quelle");
    if (!opt.json) {
        char f1[128], f2[128], f3[128];
        flags_str(c.mp.memoryTypes[hsrc.type].propertyFlags, f1, sizeof f1);
        flags_str(c.mp.memoryTypes[hdst.type].propertyFlags, f2, sizeof f2);
        flags_str(c.mp.memoryTypes[ddst.type].propertyFlags, f3, sizeof f3);
        printf("Speicher: Upload-Quelle  Typ %d [%s]\n", hsrc.type, f1);
        printf("          Readback-Ziel  Typ %d [%s]\n", hdst.type, f2);
        printf("          VRAM           Typ %d [%s]\n\n", ddst.type, f3);
    }
    fill_pattern(hsrc.map, size);
    bool ok = verify(&c, &hsrc, &ddst, &dsrc, &hdst, size);
    if (!opt.json)
        printf("Datenintegrität (Host -> VRAM -> Host): %s\n\n", ok ? "OK" : "FEHLER!");

    Result res[5] = {
        {.id = "h2d", .name = "Host -> GPU (Upload)"},
        {.id = "d2h", .name = "GPU -> Host (Readback)"},
        {.id = "bidir", .name = "Bidirektional (Summe)"},
        {.id = "rebar_write", .name = "CPU -> VRAM via BAR"},
        {.id = "rebar_read", .name = "VRAM -> CPU via BAR"},
    };

    if (opt.tests & T_H2D)
        run_dir(&c, &res[0], hsrc.buf, ddst.buf, size);
    if (opt.tests & T_D2H)
        run_dir(&c, &res[1], dsrc.buf, hdst.buf, size);
    if (opt.tests & T_BIDIR)
        run_bidir(&c, &res[2], &hsrc, &ddst, &dsrc, &hdst, size);
    if (opt.tests & T_REBAR)
        run_rebar(&c, &res[3], &res[4], size);

    if (opt.json) {
        print_json(&c, res, 5, ok, bi);
    } else {
        printf("  %-26s %7s  %7s  %7s  %7s  %5s  %4s  %6s  %7s  %s\n", "Ergebnisse in GB/s", "Mittel",
               "Median", "Min", "Max", "StAbw", "n", "Theo.", "Effiz.", "Timer");
        for (int i = 0; i < 5; i++)
            print_result(&res[i]);
        if (c.chain_load_valid) {
            printf("\n");
            print_chain("PCIe-Pfad unter Last:", &c.chain_load);
        }
        if (res[0].done) {
            printf("\n==> 3DMark-vergleichbarer Wert (Upload, Durchschnitt): %.2f GB/s", res[0].mean);
            if (res[0].theo > 0)
                printf("  (Gen%d x%d, %.0f %% der Link-Bandbreite)", pcie_gen(res[0].link_gts),
                       res[0].link_w, 100.0 * res[0].mean / res[0].theo);
            printf("\n");
        }
        printf("\nTheorie = Link-Bandbreite nach Leitungscodierung; real sind wegen\n"
               "TLP-/Protokoll-Overhead etwa 80-90 %% davon erreichbar.\n");
    }

    vkDeviceWaitIdle(c.dev);
    free_buf(&c, &hsrc);
    free_buf(&c, &hdst);
    free_buf(&c, &ddst);
    free_buf(&c, &dsrc);
    for (int i = 0; i < c.nq; i++) {
        if (c.qs[i].ts)
            vkDestroyQueryPool(c.dev, c.qs[i].qp, NULL);
        vkDestroyFence(c.dev, c.qs[i].fence, NULL);
        vkDestroyCommandPool(c.dev, c.qs[i].pool, NULL);
    }
    vkDestroyDevice(c.dev, NULL);
    vkDestroyInstance(c.inst, NULL);
    return ok ? 0 : 3;
}
