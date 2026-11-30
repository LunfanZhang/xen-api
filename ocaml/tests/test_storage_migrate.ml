(*
 * Copyright (c) Cloud Software Group, Inc.
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU Lesser General Public License as published
 * by the Free Software Foundation; version 2.1 only. with the special
 * exception on linking described in file LICENSE.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU Lesser General Public License for more details.
 *)

(* How MigrateLocal starts and stops a mirror, and undoes one that failed
   after the destination was prepared to receive it. *)

open Storage_interface
module State = Storage_migrate_helper.State
module MigrateLocal = Storage_migrate.MigrateLocal

let mirror_id = "sr/vdi"

let send_state ~failed ~mirroring =
  State.Send_state.
    {
      url= "url"
    ; dest_sr= Sr.of_string "dest_sr"
    ; remote_info=
        ( if mirroring then
            Some
              {
                dp= "remote_dp"
              ; vdi= Vdi.of_string "remote_vdi"
              ; url= "url"
              ; verify_dest= false
              }
          else
            None
        )
    ; local_dp= "local_dp"
    ; tapdev= None
    ; failed
    ; watchdog= None
    ; live_vm= Vm.of_string "0"
    ; vdi= Vdi.of_string "vdi"
    ; mirror_key= None
    ; mirror_kind= None
    }

let record ?(failed = false) ~mirroring () =
  State.add mirror_id (State.Send_op (send_state ~failed ~mirroring))

(* Runs [f] on a fresh state with a stop, a backend job stop and a cancel
   that count their calls, and fail if asked to. Returns the error [f] raised,
   if any, how many times the source was stopped and the receive cancelled,
   and whether the local record is left. The backend job stops are counted in
   [jobs]. *)
let run ?(fail_stop = false) ?(fail_cancel = false) ?(fail_job = false)
    ?(jobs = ref 0) f =
  State.persist_root := Test_common.working_area ;
  State.clear () ;
  let stops = ref 0 and cancels = ref 0 in
  let count n fail () =
    incr n ;
    if fail then failwith "cleanup failed"
  in
  let raised =
    try
      f ~stop:(count stops fail_stop) ~stop_job:(count jobs fail_job)
        ~cancel:(count cancels fail_cancel) ;
      None
    with e -> Some (Printexc.to_string e)
  in
  let left = Option.is_some (State.find_active_local_mirror mirror_id) in
  State.clear () ;
  (raised, (!stops, !cancels, left))

let outcome = Alcotest.(pair (option string) (triple int int bool))

let raised e = Some (Printexc.to_string e)

let cancelled = (0, 1, false)

(* The real [stop] cancels the receive and drops the record itself. *)
let stopped = (1, 0, true)

let abort ?fail_stop ?fail_cancel ?fail_job ?jobs ?failed ~mirroring e () =
  run ?fail_stop ?fail_cancel ?fail_job ?jobs (fun ~stop ~stop_job ~cancel ->
      record ?failed ~mirroring () ;
      MigrateLocal.abort_start ~stop ~stop_job ~cancel ~mirror_id e
  )

let mirror_failure = Storage_error (Migration_mirror_failure "mirror")

let abort_cases =
  [
    ( "fd pass failure"
    , abort ~mirroring:false
        (Storage_error (Migration_mirror_fd_failure "refused"))
    , cancelled
    )
  ; ( "source attach failure"
    , abort ~mirroring:false
        (Storage_error (Backend_error ("SR_BACKEND_FAILURE", [])))
    , cancelled
    )
  ; ( "source SR not attached"
    , abort ~mirroring:false (Storage_error (Sr_not_attached "sr"))
    , cancelled
    )
  ; ( "SMAPIv3 mirror call failure"
    , abort ~mirroring:false mirror_failure
    , cancelled
    )
  ; ( "SMAPIv3 mirror wait failure"
    , abort ~mirroring:true mirror_failure
    , cancelled
    )
  ; (* The record carries the failure to update_mirror for MIRROR_FAILED. *)
    ( "SMAPIv3 mirror failure"
    , abort ~failed:true ~mirroring:true mirror_failure
    , (0, 1, true)
    )
  ; ( "snapshot failure"
    , abort ~mirroring:true
        (Storage_error (Migration_mirror_snapshot_failure "snapshot"))
    , stopped
    )
  ; ( "copy failure"
    , abort ~mirroring:true
        (Storage_error (Migration_mirror_copy_failure "copy"))
    , stopped
    )
  ; ( "failure while mirroring"
    , abort ~mirroring:true (Failure "mirror")
    , stopped
    )
  ; ( "cancel failure"
    , abort ~fail_cancel:true ~mirroring:false (Failure "attach")
    , cancelled
    )
  ; ( "stop failure"
    , abort ~fail_stop:true ~mirroring:true (Failure "mirror")
    , stopped
    )
  ]

let test_abort (abort, expected) () =
  Alcotest.check outcome "error, stops, cancels, record left" (None, expected)
    (abort ())

(* A backend job on a SMAPIv1 SR runs until it is cancelled. Every failure
   that does not go through [stop], which cancels it itself, stops it. *)
let job_cases =
  [
    ( "backend mirror call failure"
    , (fun jobs -> abort ~jobs ~mirroring:false mirror_failure ())
    , 1
    , cancelled
    )
  ; ( "backend mirror failure"
    , (fun jobs -> abort ~jobs ~failed:true ~mirroring:true mirror_failure ())
    , 1
    , (0, 1, true)
    )
  ; ( "source attach failure"
    , (fun jobs -> abort ~jobs ~mirroring:false (Failure "attach") ())
    , 1
    , cancelled
    )
  ; ( "failure while mirroring"
    , (fun jobs -> abort ~jobs ~mirroring:true (Failure "mirror") ())
    , 0
    , stopped
    )
  ; ( "job stop failure"
    , (fun jobs -> abort ~jobs ~fail_job:true ~mirroring:false mirror_failure ())
    , 1
    , cancelled
    )
  ]

let test_job (abort, expected_jobs, expected) () =
  let jobs = ref 0 in
  Alcotest.check outcome "error, stops, cancels, record left" (None, expected)
    (abort jobs) ;
  Alcotest.(check int) "backend jobs stopped" expected_jobs !jobs

(* [start_with] with a prepared destination, unless [prepare] fails, and a
   [send_start] that runs [send]. *)
let start ?fail_stop ?fail_cancel ?(prepare = Fun.id) send =
  run ?fail_stop ?fail_cancel (fun ~stop ~stop_job ~cancel ->
      record ~mirroring:false () ;
      MigrateLocal.start_with ~mirror_id ~stop ~stop_job ~cancel ~prepare
        ~send_start:send
  )

let test_start () =
  Alcotest.check outcome "sent" (None, (0, 0, true)) (start Fun.id)

let test_start_prepare_failure () =
  let prepare () = failwith "prepare" in
  let send () = Alcotest.fail "sent to a destination that is not prepared" in
  Alcotest.check outcome "not cancelled, record dropped"
    (raised (Failure "prepare"), (0, 0, false))
    (start ~prepare send)

let test_start_sr_not_attached () =
  let send () = raise (Storage_error (Sr_not_attached "sr")) in
  Alcotest.check outcome "cancelled, API error"
    ( raised (Api_errors.Server_error (Api_errors.sr_not_attached, ["sr"]))
    , cancelled
    )
    (start send)

let test_start_cleanup_failure () =
  let send () = record ~mirroring:true () ; failwith "copy" in
  Alcotest.check outcome "original error"
    (raised (Failure "copy"), stopped)
    (start ~fail_stop:true ~fail_cancel:true send)

(* [stop_recorded] with a [stop_source] that counts as a stop and then runs
   [stop_source]. *)
let stop ?(mirroring = true) ?fail_cancel ?(stop_source = Fun.id) () =
  run ?fail_cancel (fun ~stop ~stop_job:_ ~cancel ->
      record ~mirroring () ;
      MigrateLocal.stop_recorded ~id:mirror_id
        ~stop_source:(fun _ -> stop () ; stop_source ())
        ~cancel:(fun _ -> cancel ())
  )

let test_stop () =
  Alcotest.check outcome "stopped, cancelled, record dropped"
    (None, (1, 1, false))
    (stop ())

let test_stop_source_failure () =
  let stop_source () = failwith "snapshot" in
  Alcotest.check outcome "cancelled, record dropped, error raised"
    (raised (Failure "snapshot"), (1, 1, false))
    (stop ~stop_source ())

let test_stop_cancel_failure () =
  Alcotest.check outcome "record dropped"
    (None, (1, 1, false))
    (stop ~fail_cancel:true ())

let test_stop_not_mirroring () =
  Alcotest.check outcome "nothing to cancel"
    (None, (1, 0, false))
    (stop ~mirroring:false ())

let test_stop_unknown () =
  let stop_unknown () =
    run (fun ~stop:_ ~stop_job:_ ~cancel:_ ->
        MigrateLocal.stop_recorded ~id:mirror_id
          ~stop_source:(fun _ -> Alcotest.fail "stopped an unknown mirror")
          ~cancel:(fun _ -> Alcotest.fail "cancelled an unknown mirror")
    )
  in
  Alcotest.check outcome "does not exist"
    ( raised (Storage_error (Does_not_exist ("mirror", mirror_id)))
    , (0, 0, false)
    )
    (stop_unknown ())

let test =
  List.map
    (fun (name, abort, expected) ->
      ("abort: " ^ name, `Quick, test_abort (abort, expected))
    )
    abort_cases
  @ List.map
      (fun (name, abort, jobs, expected) ->
        ("abort, backend job: " ^ name, `Quick, test_job (abort, jobs, expected))
      )
      job_cases
  @ [
      ("start", `Quick, test_start)
    ; ("start: prepare failure", `Quick, test_start_prepare_failure)
    ; ("start: source SR not attached", `Quick, test_start_sr_not_attached)
    ; ("start: cleanup failure", `Quick, test_start_cleanup_failure)
    ; ("stop", `Quick, test_stop)
    ; ("stop: source failure", `Quick, test_stop_source_failure)
    ; ("stop: cancel failure", `Quick, test_stop_cancel_failure)
    ; ("stop: not mirroring", `Quick, test_stop_not_mirroring)
    ; ("stop: unknown mirror", `Quick, test_stop_unknown)
    ]
