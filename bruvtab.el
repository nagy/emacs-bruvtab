;;; bruvtab.el --- Show bruvtab URLs for EXWM Firefox windows -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Daniel Nagy

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as
;; published by the Free Software Foundation, either version 3 of the
;; License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with this file.  If not, see
;; <https://www.gnu.org/licenses/>.

;; SPDX-License-Identifier: AGPL-3.0-or-later
;; Author: Daniel Nagy <danielnagy@posteo.de>
;; Maintainer: Daniel Nagy <danielnagy@posteo.de>
;; Version: 0.1.0
;; URL: https://github.com/nagy/emacs-bruvtab
;; Package-Requires: ((emacs "31.1"))
;; Keywords: web, tools, unix

;;; Commentary:

;; Glue between EXWM X11 windows and the bruvtab/brotab `--json' commands.
;; bruvtab identifies browser windows as "<prefix>.<window_id>" (e.g. "a.1")
;; but does not expose the X11 window id.  EXWM gives us the X11 window id
;; and the window title, so the two sides are joined by title:
;;
;;   - Firefox sets _NET_WM_NAME to "<page title> - Mozilla Firefox".
;;     EXWM copies that into the buffer-local `exwm-title'.
;;   - bruvtab's `active --json' gives each window's active tab id, and
;;     `tabs --json' gives that tab's `title'.  Strip the Firefox suffix
;;     from the X11 title and match it against the active tab title.
;;
;; This is deterministic (no ambiguity when two windows open at once) and
;; works on demand, so no background process is required.  A background
;; tracker is also provided as a fallback for cases where titles do not
;; match (e.g. windows whose title is just "Mozilla Firefox").
;;
;; Backends: `bruvtab-backend' defaults to `native', which talks HTTP
;; directly to the running bruvtab mediator over a raw socket (no Python
;; startup, no url.el overhead).  Set it to `cli' to shell out to
;; `bruvtab-program' instead.  The native backend skips the `playing'/`muted'
;; tab fields (they are not needed for URL lookup and cost extra mediator
;; round-trips).
;;
;; A lookup fetches `tabs' and `active' exactly once, probing the mediator
;; ports a single time, and threads the resulting snapshot through every
;; helper via optional SNAPSHOT arguments.

;; Entry points to try:
;;
;;   (bruvtab-windows)            => ((WINDOW-ID . TAB-COUNT) ...)
;;   (bruvtab-tabs)               => list of tab alists
;;   (bruvtab-active)             => ((WINDOW-ID . TAB-ID) ...)
;;   (bruvtab-url-for-buffer (current-buffer))  => URL or nil
;;   M-x bruvtab-show-url
;;   M-x bruvtab-start-window-tracking   (optional fallback)
;;
;; URL example, evaluated in an `exwm-mode' buffer showing Firefox:
;;
;;   (bruvtab-url-for-buffer (current-buffer))
;;     => "https://www.youtube.com/watch?v=PTuGGdDuyPI"

;;; Code:

(require 'cl-lib)
(require 'subr-x)

;; EXWM internals (declared only to keep the byte-compiler quiet).
(defvar exwm--id)
(defvar exwm--id-buffer-alist)
(defvar exwm-class-name)
(defvar exwm-instance-name)
(defvar exwm-title)

(defgroup bruvtab nil
  "Integration with bruvtab (brotab) for EXWM Firefox windows."
  :group 'web)

(defcustom bruvtab-program "bruvtab"
  "Name or path of the bruvtab executable (used by the `cli' backend)."
  :type 'string)

(defcustom bruvtab-json-argument "--json"
  "Argument that makes the bruvtab CLI emit JSON."
  :type 'string)

(defcustom bruvtab-backend 'native
  "Backend for bruvtab queries.
`native' talks HTTP directly to the running bruvtab mediator (fast, no
Python startup).  `cli' shells out to `bruvtab-program'."
  :type '(choice (const native) (const cli)))

(defcustom bruvtab-mediator-host "127.0.0.1"
  "Host the bruvtab mediator HTTP server listens on."
  :type 'string)

(defcustom bruvtab-mediator-port-min 4625
  "First port to probe for the bruvtab mediator."
  :type 'integer)

(defcustom bruvtab-mediator-port-max 4635
  "Exclusive upper bound of ports to probe (mirrors the CLI range)."
  :type 'integer)

(defcustom bruvtab-mediator-timeout 2.0
  "Timeout in seconds for native mediator HTTP requests."
  :type 'number)

(defcustom bruvtab-firefox-class-regexp
  (rx string-start
      (or "Navigator"
          "firefox"
          "Firefox"
          "firefox-esr"
          "firefox-developer-edition"
          "nightly"
          "aurora"
          "iceweasel"
          "librewolf"
          "waterfox")
      string-end)
  "Regexp matching the WM_CLASS class or instance of a Firefox window.
Tested (case-insensitively, via `case-fold-search') against both
`exwm-class-name' and `exwm-instance-name'."
  :type 'regexp)

(defconst bruvtab--firefox-brand
  (rx (opt "Mozilla ")
      (or (seq "Firefox"
               (opt (seq (1+ (syntax whitespace))
                         (or "Nightly" "Developer Edition" "ESR"
                             "Beta" "Alpha" "Preview"))))
          "Nightly"
          "Aurora"
          "Waterfox"
          "LibreWolf"
          "Iceweasel"))
  "Regexp fragment matching a Firefox-family brand.")

(defconst bruvtab--firefox-private-suffix
  (rx (opt (0+ (syntax whitespace))
           "("
           (or (seq "Private" (opt " Browsing"))
               "Work"
               "Personal")
           ")"))
  "Regexp fragment matching an optional private-window parenthetical.")

(defcustom bruvtab-firefox-title-suffix-regexp
  (rx (0+ (syntax whitespace))
      (any "-–—")
      (0+ (syntax whitespace))
      (regexp bruvtab--firefox-brand)
      (regexp bruvtab--firefox-private-suffix)
      (0+ (syntax whitespace))
      string-end)
  "Regexp matching the browser suffix Firefox appends to a window title.
The match must reach end of string.  Used only to strip the suffix from an
X11 window title before comparing it with a bruvtab tab title."
  :type 'regexp)

(defcustom bruvtab-firefox-bare-title-regexp
  (rx string-start
      (regexp bruvtab--firefox-brand)
      (regexp bruvtab--firefox-private-suffix)
      (0+ (syntax whitespace))
      string-end)
  "Regexp matching a Firefox window title that has no page title.
Such titles (e.g. \"Mozilla Firefox\") normalize to the empty string."
  :type 'regexp)

;;; CLI process + JSON -------------------------------------------------------

(defun bruvtab--call (&rest args)
  "Run `bruvtab-program' with ARGS and return stdout as a trimmed string.
Signals an error on non-zero exit."
  (with-temp-buffer
    (let ((status (apply #'call-process bruvtab-program nil (list t t) nil args)))
      (unless (eql status 0)
        (error "Bruvtab %s failed (exit %s): %s"
               (mapconcat #'shell-quote-argument args " ")
               status
               (string-trim (buffer-string))))
      (string-trim (buffer-string)))))

(defun bruvtab--json (&rest args)
  "Run bruvtab with ARGS plus `bruvtab-json-argument' and parse JSON output.
Returns a list or alist (symbol keys); JSON false/null become nil."
  (let ((out (apply #'bruvtab--call (append args (list bruvtab-json-argument)))))
    (if (string-empty-p out)
        nil
      (json-parse-string out
                         :object-type 'alist
                         :array-type 'list
                         :null-object nil
                         :false-object nil))))

;;; Native mediator backend --------------------------------------------------

(defcustom bruvtab-probe-timeout 0.5
  "Timeout in seconds for probing one mediator port.
Non-answering ports are skipped after this long instead of blocking for the
operating system's TCP connect timeout."
  :type 'number)

(defun bruvtab--native-clients ()
  "Return a list of (PREFIX HOST PORT) for live mediator ports.
PREFIX is assigned by port position (4625→\"a.\", 4626→\"b.\", ...),
matching the bruvtab CLI's positional letter assignment.  Probes run
concurrently and are bounded by `bruvtab-probe-timeout'."
  (let ((probes nil)
        (result nil))
    (cl-loop for port from bruvtab-mediator-port-min
             below bruvtab-mediator-port-max
             for index from 0
             for proc = (condition-case nil
                            (make-network-process
                             :name "bruvtab-probe"
                             :host bruvtab-mediator-host
                             :service port
                             :family 'ipv4
                             :nowait t
                             :noquery t)
                          (error nil))
             when proc
             do (push (list index proc) probes))
    (let ((deadline (+ (float-time) bruvtab-probe-timeout)))
      (while (and (cl-some (lambda (p) (eq (process-status (cadr p)) 'connect))
                           probes)
                  (< (float-time) deadline))
        (accept-process-output nil 0.001)))
    (dolist (pair probes)
      (let ((index (car pair))
            (proc (cadr pair)))
        (when (eq (process-status proc) 'open)
          (push (list (concat (string (+ ?a index)) ".")
                      bruvtab-mediator-host
                      (+ bruvtab-mediator-port-min index))
                result))
        (delete-process proc)))
    (nreverse result)))

(defun bruvtab--native-fetch (host port path)
  "Fetch a resource from the bruvtab mediator over a raw HTTP connection.
HOST and PORT locate the mediator and PATH is the request target.  The HTTP
version is 1.0.  Reads exactly Content-Length bytes, so completion is
data-driven instead of relying on EOF/sentinel delivery (which can lag in an
interactive session)."
  (let* ((chunks nil)
         (proc (condition-case nil
                   (make-network-process
                    :name "bruvtab-http"
                    :host host
                    :service port
                    :family 'ipv4
                    :nowait nil
                    :coding 'binary
                    :noquery t
                    :filter (lambda (_p chunk) (push chunk chunks)))
                 (error nil))))
    (unless proc
      (error "Bruvtab: cannot connect to %s:%d" host port))
    (unwind-protect
        (let ((request (format "GET %s HTTP/1.0\r\nHost: %s:%d\r\n\r\n"
                               path host port))
              (deadline (+ (float-time) bruvtab-mediator-timeout))
              (raw "")
              (header-end nil)
              (content-length nil))
          (process-send-string proc request)
          ;; Wait for the header terminator, then parse Content-Length.
          (while (and (null content-length) (< (float-time) deadline))
            (setq raw (mapconcat #'identity (reverse chunks) ""))
            (when (string-match (rx (opt "\r") "\n" (opt "\r") "\n") raw)
              (setq header-end (match-end 0))
              (let ((header (substring raw 0 (match-beginning 0))))
                (unless (string-match (rx string-start "HTTP/1." (any "01") " 200 ") header)
                  (error "Bruvtab: bad HTTP status from %s:%d%s" host port path))
                (when (string-match (rx "Content-Length:"
                                       (0+ (any " \t"))
                                       (group (1+ digit)))
                                    header)
                  (setq content-length (string-to-number (match-string 1 header))))))
            (unless content-length
              (accept-process-output proc 0.001)))
          (unless content-length
            (error "Bruvtab: timeout waiting for headers from %s:%d%s" host port path))
          ;; Wait until the declared body length has arrived.
          (while (and (< (length raw) (+ header-end content-length))
                      (< (float-time) deadline))
            (accept-process-output proc 0.001)
            (setq raw (mapconcat #'identity (reverse chunks) "")))
          (unless (>= (length raw) (+ header-end content-length))
            (error "Bruvtab: timeout reading body from %s:%d%s" host port path))
          (let ((body (decode-coding-string
                       (substring raw header-end (+ header-end content-length))
                       'utf-8)))
            (if (equal body "<ERROR>")
                (error "Bruvtab: mediator returned <ERROR> for %s:%d%s"
                       host port path)
              body)))
      (when (process-live-p proc) (delete-process proc)))))

(defun bruvtab--native-fetch-all (&optional want-tabs want-active)
  "Fetch tabs and/or active tabs in one pass over clients.
WANT-TABS and WANT-ACTIVE select the two parts.  Returns a list (TABS
ACTIVE); unrequested elements are nil."
  (let ((tabs nil)
        (active nil))
    (dolist (client (bruvtab--native-clients))
      (let* ((prefix (nth 0 client))
             (host (nth 1 client))
             (port (nth 2 client)))
        (when want-tabs
          (dolist (line (split-string
                         (bruvtab--native-fetch host port "/list_tabs") "\n" t))
            (let ((parts (split-string line "\t")))
              (when (>= (length parts) 3)
                (push (list (cons 'id (concat prefix (nth 0 parts)))
                            (cons 'title (nth 1 parts))
                            (cons 'url (nth 2 parts))
                            (cons 'playing nil)
                            (cons 'muted nil))
                      tabs)))))
        (when want-active
          (dolist (win-tab (split-string
                            (bruvtab--native-fetch host port "/get_active_tabs")
                            "," t))
            (let* ((tab-id (concat prefix win-tab))
                   (window-id (bruvtab--window-id-of tab-id)))
              (push (cons window-id tab-id) active))))))
    (list (nreverse tabs) (nreverse active))))

(defun bruvtab--native-tabs ()
  "Return tab alists via the native backend.
`playing'/`muted' are nil: they are not queried (extra mediator calls)."
  (car (bruvtab--native-fetch-all t nil)))

(defun bruvtab--native-active ()
  "Return ((WINDOW-ID . TAB-ID) ...) via the native backend."
  (cadr (bruvtab--native-fetch-all nil t)))

(defun bruvtab--native-snapshot ()
  "Fetch native tabs and active tabs in one pass over clients.
Returns a plist with keys `:tabs' and `:active'."
  (let ((r (bruvtab--native-fetch-all t t)))
    (list :tabs (car r) :active (cadr r))))

;;; bruvtab queries ----------------------------------------------------------

(defun bruvtab-windows ()
  "Return bruvtab windows as an alist of (WINDOW-ID . TAB-COUNT).
Derived from the tab list, matching how the bruvtab CLI computes `windows'."
  (let ((counts (make-hash-table :test 'equal))
        (order nil))
    (dolist (tab (bruvtab-tabs))
      (let ((wid (bruvtab--window-id-of (cdr (assq 'id tab)))))
        (unless (gethash wid counts)
          (push wid order))
        (puthash wid (1+ (gethash wid counts 0)) counts)))
    (mapcar (lambda (wid) (cons wid (gethash wid counts)))
            (nreverse order))))

(defun bruvtab-tabs ()
  "Return bruvtab tabs as a list of alists.
Each alist has keys `id', `title', `url', `playing' and `muted'."
  (if (eq bruvtab-backend 'native)
      (bruvtab--native-tabs)
    (bruvtab--json "tabs")))

(defun bruvtab-active ()
  "Return bruvtab active tabs as an alist of (WINDOW-ID . TAB-ID)."
  (if (eq bruvtab-backend 'native)
      (bruvtab--native-active)
    (mapcar (lambda (a)
              (let ((tab-id (cdr (assq 'id a))))
                (cons (bruvtab--window-id-of tab-id) tab-id)))
            (bruvtab--json "active"))))

(defun bruvtab--window-id-of (id)
  "Return the window-id part of bruvtab ID (\"a.1\" from \"a.1.2\").
Only strip the final \".N\" segment when a dot remains, so a plain window
id such as \"a.1\" is returned unchanged."
  (declare (pure t) (side-effect-free t))
  (if id
      (let ((dot (cl-position ?. id :from-end t)))
        (if (and dot
                 (< dot (1- (length id)))
                 (cl-position ?. id :end dot))
            (substring id 0 dot)
          id))
    id))

(defun bruvtab--tabs-by-id (&optional tabs)
  "Return a hash table mapping tab id to tab alist.
TABS defaults to the result of `bruvtab-tabs'."
  (let ((h (make-hash-table :test 'equal)))
    (dolist (tab (or tabs (bruvtab-tabs)) h)
      (puthash (cdr (assq 'id tab)) tab h))))

(defun bruvtab--window-ids-from-tabs (tabs)
  "Return unique window ids (e.g. \"a.1\") from TABS, preserving order."
  (declare (pure t) (side-effect-free t))
  (let (ids)
    (dolist (tab tabs)
      (let ((wid (bruvtab--window-id-of (cdr (assq 'id tab)))))
        (unless (member wid ids)
          (push wid ids))))
    (nreverse ids)))

(defun bruvtab-active-tab-for-window (window-id &optional snapshot)
  "Return the active tab alist for WINDOW-ID (e.g. \"a.1\"), or nil.
SNAPSHOT, when given, is a `bruvtab--snapshot' plist and avoids refetching."
  (let ((snapshot (or snapshot (bruvtab--snapshot))))
    (when-let* ((active (assoc window-id (plist-get snapshot :active))))
      (let ((tab-id (cdr active)))
        (cl-find tab-id (plist-get snapshot :tabs)
                 :key (lambda (tab) (cdr (assq 'id tab)))
                 :test #'equal)))))

(defun bruvtab-url-for-window (window-id &optional snapshot)
  "Return the URL of the active tab in WINDOW-ID, or nil.
SNAPSHOT is an optional pre-fetched snapshot plist."
  (when-let* ((tab (bruvtab-active-tab-for-window window-id snapshot)))
    (cdr (assq 'url tab))))

;;; Title normalization ------------------------------------------------------

(defun bruvtab--normalize-title (title)
  "Strip the Firefox window-title suffix from TITLE and trim it.
Returns the page-title portion used for matching bruvtab tab titles."
  (when (stringp title)
    (let ((trimmed (string-trim title)))
      (cond
       ((string-match bruvtab-firefox-bare-title-regexp trimmed) "")
       ((string-match bruvtab-firefox-title-suffix-regexp trimmed)
        (string-trim (substring trimmed 0 (match-beginning 0))))
       (t trimmed)))))

;;; X11 / EXWM side ----------------------------------------------------------

(defun bruvtab--x11-id (buffer)
  "Return the X11 window id of EXWM BUFFER, or nil."
  (with-current-buffer buffer
    (bound-and-true-p exwm--id)))

(defun bruvtab-firefox-buffer-p (buffer)
  "Return non-nil if BUFFER is an EXWM-managed Firefox window.
The WM_CLASS match is case-insensitive regardless of BUFFER's value of
`case-fold-search', which the class regexp docstring promises."
  (with-current-buffer buffer
    (let ((case-fold-search t))
      (and (bound-and-true-p exwm--id)
           (or (and (stringp exwm-class-name)
                    (string-match-p bruvtab-firefox-class-regexp exwm-class-name))
               (and (stringp exwm-instance-name)
                    (string-match-p bruvtab-firefox-class-regexp exwm-instance-name)))
           t))))

(defun bruvtab--buffer-title (buffer)
  "Return the normalized `exwm-title' of EXWM BUFFER, or nil."
  (with-current-buffer buffer
    (when (stringp exwm-title)
      (bruvtab--normalize-title exwm-title))))

(defun bruvtab--firefox-x11-windows ()
  "Return an alist of (X11-ID . BUFFER) for managed Firefox windows."
  (let (result)
    (dolist (pair exwm--id-buffer-alist)
      (let ((id (car pair))
            (buffer (cdr pair)))
        (when (and (buffer-live-p buffer)
                   (bruvtab-firefox-buffer-p buffer))
          (push (cons id buffer) result))))
    result))

;;; X11 <-> bruvtab window-id mapping ----------------------------------------

(defun bruvtab--snapshot ()
  "Fetch bruvtab tabs and active tabs once and derive lookup structures.
Returns a plist with keys `:tabs', `:active', `:tabs-by-id' and `:title->id'."
  (let* ((data (if (eq bruvtab-backend 'native)
                   (bruvtab--native-snapshot)
                 (list :tabs (bruvtab-tabs) :active (bruvtab-active))))
         (tabs (plist-get data :tabs))
         (active (plist-get data :active))
         (tabs-by-id (bruvtab--tabs-by-id tabs))
         (title->id (bruvtab--active-window-title->id active tabs-by-id)))
    (list :tabs tabs :active active
          :tabs-by-id tabs-by-id :title->id title->id)))

(defun bruvtab--active-window-title->id (&optional active tabs-by-id)
  "Return a hash table mapping normalized active-tab title -> window id.
ACTIVE and TABS-BY-ID may be supplied to avoid refetching."
  (let* ((tabs-by-id (or tabs-by-id (bruvtab--tabs-by-id)))
         (result (make-hash-table :test 'equal)))
    (dolist (a (or active (bruvtab-active)) result)
      (let* ((window-id (car a))
             (tab (gethash (cdr a) tabs-by-id)))
        (when tab
          (let ((title (bruvtab--normalize-title (cdr (assq 'title tab)))))
            (when (and (stringp title)
                       (not (hash-table-contains-p title result)))
              (puthash title window-id result))))))))

(defun bruvtab--window-id-by-title (buffer &optional snapshot)
  "Return the bruvtab window id for BUFFER by matching its title.
SNAPSHOT is an optional pre-fetched snapshot plist."
  (when-let* ((title (bruvtab--buffer-title buffer)))
    (let ((snapshot (or snapshot (bruvtab--snapshot))))
      (gethash title (plist-get snapshot :title->id)))))

;; Background window-id map (fallback when titles do not match).

(defvar bruvtab-window-id-map (make-hash-table)
  "Hash table mapping X11 window id (integer) -> bruvtab window id (string).
Maintained by `bruvtab-update-window-id-map' / `bruvtab-start-window-tracking'.")

(defcustom bruvtab-track-interval 5.0
  "Seconds between updates of `bruvtab-window-id-map' while tracking."
  :type 'number)

(defvar bruvtab--track-timer nil
  "Repeating timer of `bruvtab-start-window-tracking', or nil.")

(defun bruvtab-update-window-id-map ()
  "Recompute `bruvtab-window-id-map' from current X11 and bruvtab state.

Keeps existing mappings that are still valid; matches new Firefox windows
to bruvtab window ids by active-tab title; and, when exactly one X11 window
and one bruvtab window remain unassigned, pairs them.  Ambiguous cases are
left unassigned."
  (let* ((x11-windows (bruvtab--firefox-x11-windows))
         (x11-ids (mapcar #'car x11-windows))
         (snapshot (bruvtab--snapshot))
         (bw-ids (bruvtab--window-ids-from-tabs (plist-get snapshot :tabs)))
         (title->id (plist-get snapshot :title->id))
         (new-map (make-hash-table)))
    (cl-labels ((x11-taken-p (x) (gethash x new-map))
                (bw-taken-p (b) (member b (hash-table-values new-map)))
                (assign (x b) (puthash x b new-map)))
      ;; Retain valid existing mappings.
      (maphash (lambda (x b)
                 (when (and (memql x x11-ids) (member b bw-ids))
                   (assign x b)))
               bruvtab-window-id-map)
      ;; Title-match unmapped X11 windows.
      (dolist (pair x11-windows)
        (let ((x (car pair)))
          (unless (x11-taken-p x)
            (when-let* ((title (bruvtab--buffer-title (cdr pair)))
                        (b (gethash title title->id)))
              (unless (bw-taken-p b)
                (assign x b))))))
      ;; Single-unassigned heuristic.
      (let ((free-x (cl-remove-if #'x11-taken-p x11-ids))
            (free-b (cl-remove-if #'bw-taken-p bw-ids)))
        (when (and (= (length free-x) 1) (= (length free-b) 1))
          (assign (car free-x) (car free-b)))))
    (setq bruvtab-window-id-map new-map)))

(defun bruvtab-window-id-alist ()
  "Return `bruvtab-window-id-map' as an alist of (X11-ID . WINDOW-ID)."
  (let (result)
    (maphash (lambda (x b) (push (cons x b) result)) bruvtab-window-id-map)
    (sort result (lambda (a b) (< (car a) (car b))))))

;;;###autoload
(defun bruvtab-start-window-tracking ()
  "Start periodically refreshing `bruvtab-window-id-map'."
  (interactive)
  (bruvtab-update-window-id-map)
  (unless bruvtab--track-timer
    (setq bruvtab--track-timer
          (run-with-timer bruvtab-track-interval bruvtab-track-interval
                          #'bruvtab-update-window-id-map))))

;;;###autoload
(defun bruvtab-stop-window-tracking ()
  "Stop refreshing `bruvtab-window-id-map'."
  (interactive)
  (when bruvtab--track-timer
    (cancel-timer bruvtab--track-timer)
    (setq bruvtab--track-timer nil)))

;;; Buffer-oriented entry points ---------------------------------------------

(defun bruvtab-window-id-for-buffer (buffer &optional snapshot)
  "Return the bruvtab window id (e.g. \"a.1\") for EXWM BUFFER, or nil.
SNAPSHOT is an optional pre-fetched snapshot plist."
  (when (bruvtab-firefox-buffer-p buffer)
    (let ((x11-id (bruvtab--x11-id buffer)))
      (or (bruvtab--window-id-by-title buffer snapshot)
          (and x11-id (gethash x11-id bruvtab-window-id-map))))))

(defun bruvtab-tab-for-buffer (buffer &optional snapshot)
  "Return the active tab alist for EXWM BUFFER, or nil.
SNAPSHOT is an optional pre-fetched snapshot plist."
  (let ((snapshot (or snapshot (bruvtab--snapshot))))
    (when-let* ((window-id (bruvtab-window-id-for-buffer buffer snapshot)))
      (bruvtab-active-tab-for-window window-id snapshot))))

(defun bruvtab-url-for-buffer (buffer &optional snapshot)
  "Return the URL currently displayed in EXWM BUFFER, or nil.
BUFFER should be an `exwm-mode' buffer showing a Firefox window.
SNAPSHOT is an optional pre-fetched snapshot plist."
  (let ((snapshot (or snapshot (bruvtab--snapshot))))
    (when-let* ((tab (bruvtab-tab-for-buffer buffer snapshot)))
      (cdr (assq 'url tab)))))

;;; Commands -----------------------------------------------------------------

;;;###autoload
(defun bruvtab-show-url ()
  "Display the bruvtab URL of the current EXWM Firefox window."
  (interactive)
  (unless (bruvtab-firefox-buffer-p (current-buffer))
    (user-error "Not a Firefox EXWM window"))
  ;; Fetch once and reuse: a second snapshot would probe every mediator
  ;; port again and repeat both HTTP GETs.
  (let* ((snapshot (bruvtab--snapshot))
         (tab (bruvtab-tab-for-buffer (current-buffer) snapshot)))
    (if tab
        (message "%s" (cdr (assq 'url tab)))
      (message "No bruvtab match for %s" (buffer-name)))))

;;;###autoload
(defun bruvtab-debug ()
  "Show a debug table of EXWM Firefox windows and their bruvtab URLs."
  (interactive)
  (with-current-buffer (get-buffer-create "*bruvtab debug*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (format "%-9s %-10s %-40s %s\n" "X11-ID" "WINDOW" "TITLE" "URL"))
      (dolist (pair (bruvtab--firefox-x11-windows))
        (let* ((buffer (cdr pair))
               (window-id (ignore-errors (bruvtab-window-id-for-buffer buffer)))
               (url (and window-id (ignore-errors (bruvtab-url-for-buffer buffer)))))
          (insert (format "%-9s %-10s %-40s %s\n"
                          (car pair)
                          (or window-id "-")
                          (or (bruvtab--buffer-title buffer) "-")
                          (or url "-"))))))
    (display-buffer (current-buffer))))

;;;###autoload
(defun bruvtab-diagnose ()
  "Print timings for the native probe and fetch stages."
  (interactive)
  (let ((probe-time (car (benchmark-run 1 (bruvtab--native-clients)))))
    (message "native probe: %.4fs" probe-time))
  (dolist (client (bruvtab--native-clients))
    (let* ((host (nth 1 client))
           (port (nth 2 client))
           (tabs-time (car (benchmark-run 1 (bruvtab--native-fetch host port "/list_tabs"))))
           (active-time (car (benchmark-run 1 (bruvtab--native-fetch host port "/get_active_tabs")))))
      (message "fetch %s:%d  list_tabs %.4fs  active %.4fs"
               host port tabs-time active-time))))

(provide 'bruvtab)
;;; bruvtab.el ends here
