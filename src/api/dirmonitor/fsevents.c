#include <SDL3/SDL.h>
#include <CoreServices/CoreServices.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>

/* The lock and the pipe live as long as the monitor: dirmonitor_check_thread waits on
** the pipe (get_changes_dirmonitor) and then takes the lock, at any time, so they're
** freed only by free_dirmonitor, once that thread has ended. (They were made with each
** stream, and destroyed when it stopped: the thread, woken by that, then locked a freed
** mutex, which corrupted the heap; a restart, collecting the monitors, did it.) A new
** watch or an unwatch changes only the stream. */
struct dirmonitor_internal {
  SDL_Mutex* lock;
  char** changes;
  size_t count;
  FSEventStreamRef stream;
  int fds[2];
};

CFRunLoopRef main_run_loop;


struct dirmonitor_internal* init_dirmonitor() {
  static bool mainloop_registered = false;
  if (!mainloop_registered) {
    main_run_loop = CFRunLoopGetCurrent();
    mainloop_registered = true;
  }

  struct dirmonitor_internal* monitor = SDL_calloc(1, sizeof(struct dirmonitor_internal));
  if (!monitor) return NULL;
  monitor->lock = SDL_CreateMutex();
  if (pipe(monitor->fds) != 0) {
    monitor->fds[0] = monitor->fds[1] = -1;
  } else {
    for (int i = 0; i < 2; i++) fcntl(monitor->fds[i], F_SETFD, FD_CLOEXEC);
    // a wake-up is one byte; if the pipe is full the thread has wake-ups pending, and
    // the callback, on the main thread, mustn't block
    fcntl(monitor->fds[1], F_SETFL, O_NONBLOCK);
  }
  return monitor;
}


static void drop_changes(struct dirmonitor_internal* monitor) {
  for (size_t i = 0; i < monitor->count; i++)
    SDL_free(monitor->changes[i]);
  SDL_free(monitor->changes);
  monitor->changes = NULL;
  monitor->count = 0;
}


static void stop_monitor_stream(struct dirmonitor_internal* monitor) {
  if (monitor->stream) {
    FSEventStreamStop(monitor->stream);
    FSEventStreamUnscheduleFromRunLoop(
      monitor->stream, main_run_loop, kCFRunLoopDefaultMode
    );
    FSEventStreamInvalidate(monitor->stream);
    FSEventStreamRelease(monitor->stream);
    monitor->stream = NULL;
  }
  // the old watch's changes, unchecked, are no longer this monitor's
  SDL_LockMutex(monitor->lock);
  drop_changes(monitor);
  SDL_UnlockMutex(monitor->lock);
}


/* With dirmonitor.c's lock held and the length -1: stops the stream and wakes the
** thread, which then ends; free_dirmonitor frees the rest once it has. */
void deinit_dirmonitor(struct dirmonitor_internal* monitor) {
  if (!monitor) return;
  stop_monitor_stream(monitor);
  if (monitor->fds[1] >= 0) (void) !write(monitor->fds[1], "", 1);
}


void free_dirmonitor(struct dirmonitor_internal* monitor) {
  if (!monitor) return;
  drop_changes(monitor);
  if (monitor->fds[0] >= 0) close(monitor->fds[0]);
  if (monitor->fds[1] >= 0) close(monitor->fds[1]);
  SDL_DestroyMutex(monitor->lock);
  SDL_free(monitor);
}


static void stream_callback(
  ConstFSEventStreamRef streamRef,
  void* monitor_ptr,
  size_t numEvents,
  void* eventPaths,
  const FSEventStreamEventFlags eventFlags[],
  const FSEventStreamEventId eventIds[]
)
{
  if (numEvents <= 0) {
    return;
  }

  struct dirmonitor_internal* monitor = monitor_ptr;
  char** path_list = eventPaths;

  SDL_LockMutex(monitor->lock);
  size_t total = 0;
  if (monitor->count == 0) {
    total = numEvents;
    monitor->changes = SDL_calloc(numEvents, sizeof(char*));
  } else {
    total = monitor->count + numEvents;
    monitor->changes = SDL_realloc(
      monitor->changes,
      sizeof(char*) * total
    );
  }
  for (size_t idx = monitor->count; idx < total; idx++) {
    size_t pidx = idx - monitor->count;
    monitor->changes[idx] = SDL_malloc(strlen(path_list[pidx])+1);
    strcpy(monitor->changes[idx], path_list[pidx]);
  }
  monitor->count = total;

  if (total > 0)
    (void) !write(monitor->fds[1], "", 1);
  SDL_UnlockMutex(monitor->lock);
}


int get_changes_dirmonitor(
  struct dirmonitor_internal* monitor,
  char* buffer,
  int buffer_size
) {
  char response[1];
  if (read(monitor->fds[0], response, 1) < 0 && errno != EINTR)
    return -1;   // no pipe: the thread ends, as with dummy.c

  size_t results = 0;
  SDL_LockMutex(monitor->lock);
  results = monitor->count;
  SDL_UnlockMutex(monitor->lock);

  return results;
}


int translate_changes_dirmonitor(
  struct dirmonitor_internal* monitor,
  char* buffer,
  int buffer_size,
  int (*change_callback)(int, const char*, void*),
  void* L
) {
  SDL_LockMutex(monitor->lock);
  if (monitor->count > 0) {
    for (size_t i = 0; i<monitor->count; i++) {
      change_callback(strlen(monitor->changes[i]), monitor->changes[i], L);
      SDL_free(monitor->changes[i]);
    }
    SDL_free(monitor->changes);
    monitor->changes = NULL;
    monitor->count = 0;
  }
  SDL_UnlockMutex(monitor->lock);
  return 0;
}


int add_dirmonitor(struct dirmonitor_internal* monitor, const char* path) {
  stop_monitor_stream(monitor);
  if (!monitor->lock || monitor->fds[0] < 0) return -1;

  FSEventStreamContext context = {
    .info = monitor,
    .retain = NULL,
    .release = NULL,
    .copyDescription = NULL,
    .version = 0
  };

  CFStringRef paths[] = {
    CFStringCreateWithCString(NULL, path, kCFStringEncodingUTF8)
  };

  monitor->stream = FSEventStreamCreate(
    NULL,
    stream_callback,
    &context,
    CFArrayCreate(NULL, (const void **)&paths, 1, NULL),
    kFSEventStreamEventIdSinceNow,
    0,
    kFSEventStreamCreateFlagNone
      | kFSEventStreamCreateFlagWatchRoot
      | kFSEventStreamCreateFlagFileEvents
  );

  FSEventStreamScheduleWithRunLoop(
    monitor->stream, main_run_loop, kCFRunLoopDefaultMode
  );

  if (!FSEventStreamStart(monitor->stream)) {
    stop_monitor_stream(monitor);
    return -1;
  }

  return 1;
}


void remove_dirmonitor(struct dirmonitor_internal* monitor, int fd) {
  stop_monitor_stream(monitor);
}


int get_mode_dirmonitor() { return 1; }
