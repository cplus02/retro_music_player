// SPDX-License-Identifier: GPL-3.0-or-later
// macOS ships libarchive.tbd without headers. Only use its read-only ABI.
#include <sys/types.h>
#include <sys/stat.h>
#include <stdint.h>
struct archive;
struct archive_entry;
struct archive *archive_read_new(void);
int archive_read_support_format_zip(struct archive *);
int archive_read_support_format_7zip(struct archive *);
int archive_read_open_filename(struct archive *, const char *, size_t);
int archive_read_next_header(struct archive *, struct archive_entry **);
int archive_read_free(struct archive *);
ssize_t archive_read_data(struct archive *, void *, size_t);
mode_t archive_entry_filetype(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
