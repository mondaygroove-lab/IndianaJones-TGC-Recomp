// iOS does not let a backgrounded app use the GPU: a command buffer committed then fails ("Insufficient Permission")
// and later work can hang. The app pauses GPU submission while it is in the background (cocoa_ios.m calls
// rt_ios_gpu_pause) and the renderer's commits wait here until it is back (src/render/rn_mtl.m, rn_cb_commit).
// Same gate as the DOOM and Wolfenstein ports (there in vk_ios.c, in front of the Vulkan driver).
#include <pthread.h>
void rt_log(const char *fmt, ...);
static pthread_mutex_t gate_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate_cv = PTHREAD_COND_INITIALIZER;
static int gate_paused;
int rt_ios_gpu_paused(void) { pthread_mutex_lock(&gate_mu); int p = gate_paused; pthread_mutex_unlock(&gate_mu); return p; }
void rt_ios_gpu_pause(int paused) {
    pthread_mutex_lock(&gate_mu); int was = gate_paused; gate_paused = paused; pthread_cond_broadcast(&gate_cv); pthread_mutex_unlock(&gate_mu);
    if (was == paused) return;
    rt_log("[gpu] GPU work %s\n", paused ? "paused (app in the background)" : "resumed");
}
void rt_ios_gpu_wait_active(void) {
    pthread_mutex_lock(&gate_mu);
    while (gate_paused) pthread_cond_wait(&gate_cv, &gate_mu);
    pthread_mutex_unlock(&gate_mu);
}
