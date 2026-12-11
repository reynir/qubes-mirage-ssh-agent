open Lwt.Infix

let src = Logs.Src.create "unikernel" ~doc:"Main unikernel code"
module Log = (val Logs.src_log src : Logs.LOG)

(* qrexec in Qubes 4.1 and later always sends "qubes.SshAgent+<arg>", appending
   "+" when the caller gave no argument; older releases sent "qubes.SshAgent ". *)
let prefixes = [ "QUBESRPC qubes.SshAgent+"; "QUBESRPC qubes.SshAgent " ]
let max_agent_msg_len = 256 * 1024

let with_faraday (f : Faraday.t -> unit) : string =
  let buf = Faraday.create 1024 in
  f buf;
  Faraday.serialize_to_string buf

let bigstring_of_unconsumed { Angstrom.Buffered.buf; len; off } =
  Bigarray.Array1.sub buf off len

let check_header_bounds hdr_buf =
  if String.length hdr_buf < 4 then Ok ()
  else
    let msg_len = String.get_int32_be hdr_buf 0 in
    if Int32.compare msg_len 1l < 0
       || Int32.compare msg_len (Int32.of_int max_agent_msg_len) > 0
    then Error (Printf.sprintf "SSH agent frame length out of bounds: %ld" msg_len)
    else Ok ()

let string_of_unconsumed { Angstrom.Buffered.buf; len; off } =
  let n = min len 4 in
  String.init n (fun i -> Bigarray.Array1.get buf (off + i))

let handler ~user command flow : int Lwt.t =
  Log.info (fun f -> f "Connection %S:%S\n" user command);
  if not (List.exists (fun prefix -> String.starts_with ~prefix command) prefixes)
  then begin Log.info (fun f -> f "Wrong prefix");
    Lwt.return 1 end
  else
    let rec loop hdr_prefix (state : Ssh_agent.any_ssh_agent_request Angstrom.Buffered.state) =
      match check_header_bounds hdr_prefix with
      | Error e ->
        Log.warn (fun f -> f "%s" e);
        Lwt.return 1
      | Ok () ->
      match state with
      | Angstrom.Buffered.Done (u, Ssh_agent.Any_request req) ->
        let resp = Agent.handler req in
        let resp = with_faraday (fun t ->
            Ssh_agent.Serialize.write_ssh_agent_response t resp) in
        Qubes.RExec.Flow.write flow (Cstruct.of_string resp) >>= fun () ->
        let state = Angstrom.Buffered.parse Ssh_agent.Parse.ssh_agentc_message in
        let state = Angstrom.Buffered.feed state
            (`Bigstring (bigstring_of_unconsumed u)) in
        loop (string_of_unconsumed u) state
      | Angstrom.Buffered.Partial _ ->
        Qubes.RExec.Flow.read flow >>= begin function
          | `Eof ->
            let state = Angstrom.Buffered.feed state `Eof in
            loop hdr_prefix state
          | `Ok input ->
            let s_in = Cstruct.to_string input in
            let hdr_prefix =
              if String.length hdr_prefix >= 4 then hdr_prefix
              else
                let need = min (4 - String.length hdr_prefix) (String.length s_in) in
                hdr_prefix ^ String.sub s_in 0 need
            in
            match check_header_bounds hdr_prefix with
            | Error e ->
              Log.warn (fun f -> f "%s" e);
              Lwt.return 1
            | Ok () ->
              let state = Angstrom.Buffered.feed state (`Bigstring (Cstruct.to_bigarray input)) in
              loop hdr_prefix state
        end
      | Angstrom.Buffered.Fail ({ Angstrom.Buffered.len = 0; _ }, _, _e) ->
        (* Connection closed with no partial messages *)
        Lwt.return 0
      | Angstrom.Buffered.Fail (_, _, e) ->
        (* Connection closed with partial message *)
        Log.debug (fun f -> f "Error parsing request: %s" e);
        Lwt.return 1
    in
    let state = Angstrom.Buffered.parse Ssh_agent.Parse.ssh_agentc_message in
    loop "" state

module Main (Random : Mirage_random.S) (DB : Qubes.S.DB) = struct

  (* We don't use the GUI, but it's interesting to keep an eye on it.
     If the other end dies, don't let it take us with it (can happen on log out). *)
  let watch_gui gui =
    Lwt.async (fun () ->
      Lwt.try_bind
        (fun () ->
           gui >>= fun gui ->
           Log.info (fun f -> f "GUI agent connected");
           Qubes.GUI.listen gui ()
        )
        (fun _ -> assert false)
        (fun ex ->
          Log.warn (fun f -> f "GUI thread failed: %s" (Printexc.to_string ex));
          Lwt.return ()
        )
    )

  let start _random (_qubesdb : DB.t) =
    Log.info (fun f -> f "Starting...");
    let qrexec = Qubes.RExec.connect ~domid:0 () in
    Qubes.GUI.connect ~domid:0 () |> watch_gui;
    qrexec >>= fun qrexec ->
    let agent_listener = Qubes.RExec.listen qrexec
        handler in
    Lwt.async (fun () -> Xen_os.Lifecycle.await_shutdown_request () >>=
                fun (`Poweroff | `Reboot) -> Qubes.RExec.disconnect qrexec);
    Log.info (fun f -> f "Ready to listen");
    agent_listener

end
