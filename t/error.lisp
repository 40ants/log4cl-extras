(defpackage #:log4cl-extras-test/error
  (:use #:cl)
  (:import-from #:rove
                #:deftest
                #:testing
                #:ok)
  (:import-from #:hamcrest/rove
                #:assert-that)
  (:import-from #:log4cl-extras-test/utils
                #:log-message)
  (:import-from #:log4cl-extras/error)
  (:import-from #:log4cl-extras/secrets
                #:with-secrets)
  (:import-from #:hamcrest/matchers
                #:has-plist-entries
                #:_))
(in-package log4cl-extras-test/error)

;; Without this settings compiler might
;; not show variables in stack frames
;; and tests will fail:
(declaim (optimize (debug 3)))


(defun return-backtrace (probe)
  ;; The PROBE argument is used by callers to keep their own
  ;; arguments alive during the backtrace rendering, because
  ;; newer SBCL versions don't show variables which are not
  ;; live at the moment of the call:
  (declare (ignore probe))
  (log4cl-extras/error:print-backtrace :stream nil))


(defun process-request (uri env)
  "Just a test function to have something in the backtrace"
  (format nil "~A ~A"
          uri
          env)
  ;; Passing the arguments into the nested call, keeps them alive
  ;; during the backtrace rendering:
  (return-backtrace (list uri env)))

(defun remove-cookies (function-name args)
  (let ((new-args (copy-tree args)))
    (setf (getf (second new-args) :cookies)
          :hidden)
    (values function-name
            new-args)))


(deftest test-filter-call-arguments-in-traceback
  (let ((env '(:headers (1 2 3)
               :cookies ("some" "secrets")))
        (uri "/index.html"))
    (testing "By default, ENV argument should contain :COOKIES"
      (let ((backtrace
              (process-request "/index.html"
                               env)))
        (ok (search "secrets" backtrace))))

    (testing "But we can write a function for filtering"
      (let ((original-env (copy-tree env)))
        (multiple-value-bind (func-name arguments)
            (remove-cookies 'process-request (list uri env))
          (declare (ignore func-name))
          
          (testing "This function should not change original arguments"
            (ok (equal env original-env)))
          (testing "And it should return a new symbol and arguments as a two values"
            (let ((new-env (second arguments)))
              (ok (equal new-env
                         '(:headers (1 2 3)
                           :cookies :hidden))))))))

    (testing "When function is added to \"log4cl-extras/error:*args-filters*\", it can change arguments in a backtrace"
      (let ((prev-value log4cl-extras/error:*args-filters*))
        (setf log4cl-extras/error:*args-filters*
              (list 'remove-cookies))
        (unwind-protect
             (testing "Now backtrace shouldn't include secret values"
               (let ((backtrace
                       (process-request "/index.html"
                                        env)))
                 (ok (not (search "secrets" backtrace)))))
          (setf log4cl-extras/error:*args-filters*
                prev-value))))))


;; A fake token. Never use a real one in tests.
(defparameter +fake-token+
  "TEST-SECRET-TOKEN-XYZ")


(defun call-max-api (headers)
  "Imitates a request to the external API, passing the headers alist.
   The headers argument is kept alive, so backtrace renderer
   will see it as a cons argument of this frame."
  (let ((backtrace
          (log4cl-extras/error:print-backtrace :stream nil)))
    ;; Referencing headers after the call, to keep them
    ;; alive during the backtrace rendering:
    (list backtrace headers)))


(defun render-frame (call args)
  "Renders a single stack frame into a string. A helper to test
   LOG4CL-EXTRAS/ERROR::FORMAT-FRAME directly, independently
   of how the underlying Lisp collects frame arguments."
  (let ((stream (make-string-output-stream)))
    (log4cl-extras/error::format-frame stream
                                       0
                                       call
                                       args
                                       "file.lisp"
                                       42)
    (get-output-stream-string stream)))


(deftest test-frame-with-cons-argument-does-not-crash-printing
  ;; Regression test. This is the situation from the production,
  ;; where an API request was performed with an alist of headers
  ;; and the backtrace printer crashed, replacing the whole
  ;; traceback with a message about another error.
  (let ((backtrace
          (first
           (with-secrets (+fake-token+)
             (call-max-api (list (cons "Authorization"
                                       +fake-token+)))))))
    (testing "Backtrace should be rendered"
      (ok (search "Traceback (most recent call last):"
                  backtrace)))

    (testing "Printing of the frame should not fail with an \"another error\" message"
      (ok (not (search "Unable to get traceback because of another error during printing"
                       backtrace))))

    (testing "Header's name should be visible in the frame"
      (ok (search "Authorization" backtrace)))

    (testing "And the token should be masked"
      (ok (not (search +fake-token+ backtrace)))))

  (let ((backtrace
          (first
           (call-max-api (list (cons "Content-Type"
                                     "application/json"))))))
    (testing "A cons argument without secrets should be printed as-is"
      (ok (search "Content-Type" backtrace)))))


(deftest test-printing-error-does-not-leak-frame-data
  ;; This test imitates a crash which happened in production:
  ;; some args-filter failed on a cons argument ("Authorization" . "token")
  ;; and signaled an error, whose message included the whole cons with
  ;; a secret token inside. Previously, PRINT-BACKTRACE printed that
  ;; condition with ~A, and the secret leaked into the log.
  (let ((crashing-filter
          (lambda (func-name args)
            (declare (ignore func-name args))
            ;; On SBCL, an attempt to compare a secret with a cons
            ;; signals exactly this error, with the whole cons
            ;; embedded into the message:
            (error "~S is not a string designator."
                   (cons "Authorization" +fake-token+)))))
    (let ((prev-value log4cl-extras/error:*args-filters*))
      (setf log4cl-extras/error:*args-filters*
            (list crashing-filter))
      (unwind-protect
           (let ((backtrace
                   (log4cl-extras/error:print-backtrace :stream nil)))
             (testing "Printer should report, that it was unable to render the traceback"
               (ok (search "Unable to get traceback because of another error during printing"
                           backtrace)))

             (testing "But the report should not contain the frame data with a secret"
               (ok (not (search +fake-token+ backtrace)))
               (ok (not (search "Authorization" backtrace)))))
        (setf log4cl-extras/error:*args-filters*
              prev-value)))))


(defclass unprintable-arg ()
  ((name :initarg :name
         :reader unprintable-arg-name))
  (:documentation "An object, which signals an error when printed.
   The error message embeds the object's value, like it happens
   with SBCL's errors about wrong string designators."))


(defmethod print-object ((obj unprintable-arg) stream)
  (declare (ignore stream))
  ;; We are formatting the message before signaling, to make sure,
  ;; the value is embedded into the message text. Some libraries
  ;; build errors this way and the value leaks if the condition
  ;; is printed by the backtrace generator.
  (error (format nil "Unable to print the value ~A."
                 (unprintable-arg-name obj))))


(deftest test-unprintable-argument-does-not-leak-data
  ;; When some frame argument can not be printed, the note about
  ;; the failure should not include the condition, because the
  ;; condition's message can contain the unprintable value itself.
  (let ((output
          (render-frame 'some-function
                        (list (make-instance 'unprintable-arg
                                             :name +fake-token+)))))
    (testing "Frame should be rendered with a note about the unprintable argument"
      (ok (search "[unable to format because of" output)))

    (testing "But the note should not include the argument's value"
      (ok (not (search +fake-token+ output))))))


(deftest test-arguments-are-rendered-as-single-lines
  ;; Arguments of the frame should pass through the same sanitizing
  ;; pipeline as the call itself: first, they should be stringified
  ;; and only then remove-newlines and limit-length should be applied.
  ;; Otherwise log collectors may discard the whole entry because
  ;; of multiline or overlong lines.
  (let ((output
          (render-frame 'some-function
                        (list "first-line
second-line"
                              (concatenate 'string
                                           (make-string 200
                                                        :initial-element #\x)
                                           "TAIL-MARKER")))))
    (testing "Newlines inside the string argument should be removed"
      (ok (not (search "first-line
second-line" output)))
      (ok (search "first-line second-line" output)))

    (testing "Long arguments should be limited to *max-call-length*"
      (ok (not (search "TAIL-MARKER" output)))))

  (let ((output
          ;; Even if some args-filter returns garbage instead of
          ;; the function's name, the frame should not crash the
          ;; whole traceback:
          (render-frame (cons "Authorization" "some-value")
                        (list))))
    (testing "Non-string call should be stringified before string processing"
      (ok (not (search "Unable to get traceback" output)))
      (ok (search "Authorization" output)))))
