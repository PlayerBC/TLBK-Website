import {credentials, endpoint, field, HttpError, json, readBody, storageRequest, uuid} from "../_shared/server.ts";
import {imageType, MAX_IMAGE_BYTES} from "../_shared/images.ts";

async function bookingProof(action: string, payload: Record<string, unknown>) {
  const {url, key} = credentials();
  const response = await fetch(`${url}/rest/v1/rpc/academy_booking_proof`, {
    method: "POST",
    headers: {apikey:key, Authorization:`Bearer ${key}`, "Content-Type":"application/json"},
    body: JSON.stringify({p_action:action, p_payload:payload}),
    signal: AbortSignal.timeout(15000),
  });
  const data = await response.json().catch(() => null);
  if (!response.ok) throw new HttpError(response.status >= 500 ? 503 : 400, data?.message || "Could not verify this class payment.");
  return data;
}

Deno.serve(endpoint(async (request, headers) => {
  const type = request.headers.get("content-type") || "";
  if (!type.startsWith("multipart/form-data;")) throw new HttpError(400, "Choose one receipt image.");
  const bytes = await readBody(request, MAX_IMAGE_BYTES + 65536);
  let form: FormData;
  try { form = await new Response(bytes, {headers:{"Content-Type":type}}).formData(); }
  catch { throw new HttpError(400, "The upload form is invalid."); }
  const input = {
    id: uuid(form.get("id"), "Booking ID"),
    token: field(form.get("token"), "Group link", 64, true),
    revision: field(form.get("revision"), "Payment request", 12, true),
    reference: field(form.get("reference"), "Payment reference", 200),
  };
  const file = form.get("file");
  if (!(file instanceof File) || form.getAll("file").length !== 1) throw new HttpError(400, "Choose one receipt image.");
  await bookingProof("authorize", input);
  const contents = new Uint8Array(await file.arrayBuffer());
  const image = imageType(contents);
  const path = `${input.id}/${crypto.randomUUID()}.${image.extension}`;
  await storageRequest(`object/academy-payment-proofs/${path}`, "POST", contents, image.mime);
  try {
    return json(await bookingProof("submit", {...input, path}), 201, headers);
  } catch (error) {
    // A lost response may follow a committed proof. Only remove an object after a definitive rejection.
    if (error instanceof HttpError && error.status === 400) {
      await storageRequest("object/academy-payment-proofs", "DELETE", JSON.stringify({prefixes:[path]}), "application/json").catch(() => {});
    }
    throw error;
  }
}));
