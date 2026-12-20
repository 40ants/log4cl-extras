(defpackage #:log4cl-extras-test/secrets
  (:use #:cl)
  (:import-from #:rove
                #:deftest
                #:testing
                #:ok)
  (:import-from #:hamcrest/rove
                #:assert-that)
  (:import-from #:log4cl-extras-test/utils
                #:log-message)
  (:import-from #:hamcrest/matchers
                #:has-plist-entries
                #:_)
  (:import-from #:log4cl-extras/secrets
                #:make-secrets-replacer
                #:with-secrets)
  (:import-from #:log4cl-extras/error
                #:placeholder-name
                #:placeholder-p)
  (:import-from #:secret-values
                #:conceal-value))
(in-package log4cl-extras-test/secrets)

;; Without this settings compiler might
;; not show variables in stack frames
;; and tests will fail:
(declaim (optimize (debug 3)))


(deftest test-secrets-replacer
  (let ((remover (make-secrets-replacer)))
    (testing "Remover should replace SECRET-VALUE with a placeholder"
      (multiple-value-bind (func-name result)
          (funcall remover
                   'foo
                   (list :blah (conceal-value "Passw0rd")))
        (declare (ignore func-name))
        (ok (eql (first result)
                 :blah))
        (ok (placeholder-p (second result)))
        (ok (string= (placeholder-name (second result))
                     "secret value"))))

    (testing "Remover should remember the secret values and replace them in raw form too"
      ;; This is necessary, because traceback can match the situation when DB error occur
      ;; and DB password is already unwrapped in some frames.

      (multiple-value-bind (func-name result)
          (funcall remover
                   'foo
                   (list :blah
                         ;; This is a secret in raw form,
                         ;; and not it should be replaced,
                         ;; because our replacer already
                         ;; learned from the first part of
                         ;; the test, that this value is a
                         ;; secret.
                         "Passw0rd"))
        (declare (ignore func-name))
        (ok (eql (first result)
                 :blah))
        (ok (placeholder-p (second result)))
        (ok (string= (placeholder-name (second result))
                     "secret value"))))
    
    (testing "Remover should be able to replace secret values even in strings nested in the lists"
      ;; This is necessary, because traceback can be built for some HTTP request and
      ;; authorization headers might appear on the stack.
      
      (multiple-value-bind (func-name result)
          (funcall remover
                   'foo
                   (list :blah
                         (list (cons "Authorization" "OAuth Passw0rd"))))
        (declare (ignore func-name))
        (ok (eql (first result)
                 :blah))
        (ok (equal (second result)
                   (list (cons "Authorization" "OAuth #<secret value>"))))))))


;; A fake token. Never use a real one in tests.
(defparameter +fake-token+
  "TEST-SECRET-TOKEN-XYZ")


(defun request-with-arg (arg)
  "Imitates a request which keeps ARG alive during the backtrace
   rendering, so the renderer will see it as an argument of this frame."
  (let ((backtrace
          (log4cl-extras/error:print-backtrace :stream nil)))
    ;; Referencing arg after the call, to keep it
    ;; alive during the backtrace rendering:
    (list backtrace arg)))


(deftest test-secrets-replacer-replaces-secrets-in-nested-conses
  ;; Regression test for the production incident, where the token
  ;; was passed as ("Authorization" . "token") and was not replaced,
  ;; because the replacer checked only the top-level arguments.
  (let ((remover (make-secrets-replacer :secrets (list +fake-token+))))
    (testing "Secret in a dotted cons should be replaced with a placeholder"
      (multiple-value-bind (func-name result)
          (funcall remover
                   'make-request
                   (list (cons "Authorization" +fake-token+)))
        (declare (ignore func-name))
        (let ((arg (first result)))
          (ok (equal (first arg)
                     "Authorization"))
          (ok (placeholder-p (rest arg)))
          (ok (string= (placeholder-name (rest arg))
                       "secret value")))))

    (testing "Secrets nested deeper in the list of arguments should be replaced"
      (multiple-value-bind (func-name result)
          (funcall remover
                   'make-request
                   (list :headers
                         (list (cons "Authorization" +fake-token+)
                               (cons "Content-Type" "application/json"))))
        (declare (ignore func-name))
        (let ((headers (getf result
                             :headers)))
          (ok (placeholder-p
               (rest (assoc "Authorization" headers
                            :test #'string=))))
          (ok (equal (rest (assoc "Content-Type" headers
                                  :test #'string=))
                     "application/json")))))

    (testing "Secret inside a longer string in a cons should be replaced"
      (multiple-value-bind (func-name result)
          (funcall remover
                   'make-request
                   (list (cons "Authorization"
                               (concatenate 'string
                                            "bearer "
                                            +fake-token+))))
        (declare (ignore func-name))
        (ok (equal (rest (first result))
                   "bearer #<secret value>"))))))


(deftest test-with-secrets-masks-token-in-cons-argument
  ;; This is the situation from the production, where a bot's token
  ;; was passed to an HTTP library inside the headers alist and leaked
  ;; into the traceback after an API error.
  (let ((backtrace
          (first
           (with-secrets (+fake-token+)
             (request-with-arg (list (cons "Authorization"
                                           +fake-token+)))))))
    (testing "Backtrace should be rendered"
      (ok (search "Traceback (most recent call last):"
                  backtrace)))

    (testing "Header's name should be printed"
      (ok (search "Authorization" backtrace)))

    (testing "But the token should not appear in the output"
      (ok (not (search +fake-token+ backtrace))))))


(deftest test-with-secrets-masks-token-in-plain-argument
  ;; A plain string argument, equal to the secret, should be
  ;; replaced as before.
  (let ((backtrace
          (first
           (with-secrets (+fake-token+)
             (request-with-arg +fake-token+)))))
    (testing "Backtrace should be rendered"
      (ok (search "Traceback (most recent call last):"
                  backtrace)))

    (testing "And the token should not appear in the output"
      (ok (not (search +fake-token+ backtrace))))))
