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

open Storage_interface

let dest_sr = Sr.of_string "dest_sr"

let base = Vdi.of_string "base"

let failure = Storage_error (Backend_error ("SR_BACKEND_FAILURE_110", []))

(* A destination whose resize or set_content_id fails on demand, and which
   records the VDIs it destroys. *)
let destination ?(fail_resize = false) ?(fail_set_content_id = false) () =
  let destroyed = ref [] in
  let module Impl : Storage_interface.Server_impl = struct
    include (
      Storage_skeleton :
        module type of Storage_skeleton with module VDI := Storage_skeleton.VDI
    )

    module VDI = struct
      include Storage_skeleton.VDI

      let created vdi virtual_size = {default_vdi_info with vdi; virtual_size}

      let stat _ ~dbg:_ ~sr:_ ~vdi = created vdi 1L

      let clone _ ~dbg:_ ~sr:_ ~vdi_info:_ = created (Vdi.of_string "clone") 1L

      let snapshot _ ~dbg:_ ~sr:_ ~vdi_info =
        created (Vdi.of_string "snapshot") vdi_info.virtual_size

      let set_name_label _ ~dbg:_ ~sr:_ ~vdi:_ ~new_name_label:_ = ()

      let set_name_description _ ~dbg:_ ~sr:_ ~vdi:_ ~new_name_description:_ =
        ()

      let add_to_sm_config _ ~dbg:_ ~sr:_ ~vdi:_ ~key:_ ~value:_ = ()

      let resize _ ~dbg:_ ~sr:_ ~vdi:_ ~new_size =
        if fail_resize then raise failure ;
        new_size

      let set_content_id _ ~dbg:_ ~sr:_ ~vdi:_ ~content_id:_ =
        if fail_set_content_id then raise failure

      let destroy _ ~dbg:_ ~sr:_ ~vdi =
        destroyed := Vdi.string_of vdi :: !destroyed
    end
  end in
  let module Server = Storage_interface.Server (Impl) () in
  let module Remote = StorageAPI (Idl.Exn.GenClient (struct
    let rpc = Server.process
  end)) in
  ((module Remote : Storage_migrate_helper.SMAPIv2), destroyed)

let raises_failure name f =
  Alcotest.check_raises name failure (fun () -> ignore (f ()))

let destroyed_vdis name expected destroyed =
  Alcotest.(check (list string)) name expected !destroyed

let test_create_destination_vdi () =
  let create remote virtual_size =
    Storage_smapiv3_migrate.create_destination_vdi remote ~dbg:"dbg" ~dest_sr
      ~vdi_info:{default_vdi_info with virtual_size}
      ~dest_base:(Some base)
  in
  let remote, destroyed = destination () in
  let clone = create remote 2L in
  Alcotest.(check string) "the clone" "clone" (Vdi.string_of clone.vdi) ;
  Alcotest.(check int64) "grown" 2L clone.virtual_size ;
  destroyed_vdis "nothing destroyed" [] destroyed ;
  let remote, destroyed = destination ~fail_resize:true () in
  raises_failure "the resize fails" (fun () -> create remote 2L) ;
  destroyed_vdis "the clone is destroyed" ["clone"] destroyed

let test_create_destination_snapshot () =
  let create remote =
    Storage_smapiv3_migrate.create_destination_snapshot remote ~dbg:"dbg"
      ~dest_sr ~dest_vdi_info:default_vdi_info ~src_content_id:"content"
  in
  let remote, destroyed = destination () in
  let snapshot = create remote in
  Alcotest.(check string) "the content_id" "content" snapshot.content_id ;
  destroyed_vdis "nothing destroyed" [] destroyed ;
  let remote, destroyed = destination ~fail_set_content_id:true () in
  raises_failure "set_content_id fails" (fun () -> create remote) ;
  destroyed_vdis "the snapshot is destroyed" ["snapshot"] destroyed

let test =
  [
    ("create_destination_vdi", `Quick, test_create_destination_vdi)
  ; ("create_destination_snapshot", `Quick, test_create_destination_snapshot)
  ]
