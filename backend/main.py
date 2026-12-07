import asyncio
import time
import platform
if platform.system() == "Windows":
    asyncio.set_event_loop_policy(asyncio.WindowsSelectorEventLoopPolicy())

from fastapi import FastAPI, Form, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from fastapi.middleware.cors import CORSMiddleware
from typing import Optional
import re
import uvicorn
from vtop_scraper import VTOPSession

app = FastAPI(title="VTOP Backend")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

sessions = {}
AUTH_LOGS = []

def log_auth(msg: str):
    timestamp = time.strftime("%Y-%m-%d %H:%M:%S")
    entry = f"[{timestamp}] {msg}"
    print(entry)
    AUTH_LOGS.append(entry)
    if len(AUTH_LOGS) > 300:
        AUTH_LOGS.pop(0)

def get_session(username: str) -> Optional[VTOPSession]:
    if not username:
        return None
    return (
        sessions.get(username)
        or sessions.get(username.upper())
        or sessions.get(username.lower())
        or sessions.get(username.strip())
        or sessions.get(username.strip().upper())
    )

def _format_backend_error(e: Exception) -> str:
    """Convert raw Python/httpx/VTOP exceptions into plain-English messages."""
    raw = str(e).strip()
    lower = raw.lower()
    if "session expired" in lower or "not logged in" in lower:
        return "Your VTOP session has expired. Please refresh or log in again."
    if any(k in lower for k in ("timed out", "timeout", "readtimeout", "connecttimeout")):
        return "VTOP took too long to respond. Please wait a few seconds and try again."
    if any(k in lower for k in ("connecterror", "networkerror", "connection refused", "name resolution", "getaddrinfo", "ssl", "certificate", "reset by peer", "broken pipe", "remoteprotocolerror")):
        return "Could not reach the VTOP server right now. VTOP may be down or busy—please try again shortly."
    if "captcha" in lower:
        return "Could not solve the VTOP captcha automatically. Please try again."

    # Strip internal method prefixes so non-technical users see only the clear reason
    cleaned = re.sub(
        r"^(?:Failed to [^:]+|Weekend outing error|General outing error|Error)\s*:\s*",
        "",
        raw,
        flags=re.IGNORECASE,
    ).strip()
    lower_clean = cleaned.lower()
    if not cleaned or any(tech in lower_clean for tech in ("traceback", "httpx.", "attributeerror", "typeerror", "keyerror", "indexerror", "<html", "noneType".lower())):
        return "Something went wrong while talking to VTOP. Please try again in a moment."
    return cleaned

def handle_exception(e: Exception):
    print(f"[API ERROR] {type(e).__name__}: {e}")
    err_str = str(e).lower()
    if "session expired" in err_str or "not logged in" in err_str:
        raise HTTPException(status_code=401, detail="Your VTOP session has expired. Please refresh or log in again.")
    if any(k in err_str for k in ("timed out", "timeout")):
        raise HTTPException(status_code=504, detail=_format_backend_error(e))
    if any(k in err_str for k in ("connecterror", "networkerror", "connection refused", "getaddrinfo", "ssl")):
        raise HTTPException(status_code=503, detail=_format_backend_error(e))
    raise HTTPException(status_code=500, detail=_format_backend_error(e))


# ── Health & Debug ────────────────────────────────────────────────────────────
@app.get("/health")
async def health():
    return {"status": "ok"}

@app.get("/debug/auth-logs")
async def get_auth_logs():
    return {"count": len(AUTH_LOGS), "logs": AUTH_LOGS}


# ── Auth ─────────────────────────────────────────────────────────────────────
@app.post("/login")
async def login(username: str = Form(...), password: str = Form(...)):
    user_tag = f"{username[:4]}****" if len(username) >= 4 else username
    log_auth(f"Login request initiated for user {user_tag}")
    scraper = VTOPSession()
    try:
        status = await scraper.login(username, password)
        if status == "success":
            sessions[username] = scraper
            sessions[username.strip()] = scraper
            sessions[username.strip().upper()] = scraper
            log_auth(f"Login successful for {user_tag}")
            return {"status": "success", "detail": "Login successful"}
        elif status == "otp_required":
            sessions[username] = scraper
            sessions[username.strip()] = scraper
            sessions[username.strip().upper()] = scraper
            log_auth(f"Login OTP required for {user_tag}")
            return {"status": "otp_required", "detail": "OTP Required"}
        elif status == "invalid_credentials":
            log_auth(f"Login rejected: invalid credentials for {user_tag}")
            raise HTTPException(
                status_code=401,
                detail="Invalid Username or Password. Please check your credentials and try again."
            )
        elif "account locked" in status.lower() or "maximum fail attempts" in status.lower():
            log_auth(f"Login rejected: account locked for {user_tag}")
            raise HTTPException(
                status_code=403,
                detail="Account locked due to maximum failed attempts. Please use Forgot Password on VTOP."
            )
        else:
            log_auth(f"Login failed for {user_tag}: {status[:100]}")
            raise HTTPException(
                status_code=400,
                detail=status if len(status) < 120 else "Login failed. Please check your credentials and try again."
            )
    except HTTPException:
        raise
    except Exception as e:
        log_auth(f"Login exception for {user_tag}: {e}")
        handle_exception(e)

@app.post("/verify-otp")
async def verify_otp(username: str = Form(...), otp: str = Form(...)):
    user_tag = f"{username[:4]}****" if len(username) >= 4 else username
    clean_otp = re.sub(r"\s+", "", str(otp or ""))
    log_auth(f"Verify OTP request for user {user_tag} (otp length={len(clean_otp)})")
    
    session = get_session(username)
    if not session:
        log_auth(f"Verify OTP: No active session found for {user_tag}")
        raise HTTPException(
            status_code=401,
            detail="Session expired. Please log in again to receive a fresh OTP."
        )
    try:
        status, detail = await session.submit_otp(clean_otp)
        log_auth(f"Verify OTP outcome for {user_tag}: status='{status}', detail='{detail}'")
        if status == "success":
            return {"status": "success", "detail": detail or "OTP verified successfully"}
        elif status == "invalid_otp":
            return {
                "status": "invalid_otp",
                "detail": detail or "Invalid OTP code. Please check your latest email and try again."
            }
        elif status == "otp_expired":
            return {
                "status": "otp_expired",
                "detail": detail or "OTP has expired. Please tap 'Resend code' to get a fresh code."
            }
        else:
            return {
                "status": "failed",
                "detail": detail or "OTP verification failed. Please try again or request a new code."
            }
    except Exception as e:
        log_auth(f"Verify OTP exception for {user_tag}: {e}")
        handle_exception(e)

@app.post("/resend-otp")
async def resend_otp(username: str = Form(...)):
    user_tag = f"{username[:4]}****" if len(username) >= 4 else username
    log_auth(f"Resend OTP requested for user {user_tag}")
    
    session = get_session(username)
    if not session:
        log_auth(f"Resend OTP: No active session found for {user_tag}")
        raise HTTPException(
            status_code=401,
            detail="Session expired. Please log in again to receive a fresh OTP."
        )
    try:
        status, detail = await session.resend_otp()
        log_auth(f"Resend OTP outcome for {user_tag}: status='{status}', detail='{detail}'")
        if status == "success":
            return {
                "status": "success",
                "detail": detail or "A fresh verification code has been sent to your registered email."
            }
        elif status == "otp_expired":
            return {
                "status": "otp_expired",
                "detail": detail or "Session expired on VTOP. Please log in again."
            }
        else:
            return {
                "status": "failed",
                "detail": detail or "Could not resend OTP. Please try logging in again."
            }
    except Exception as e:
        log_auth(f"Resend OTP exception for {user_tag}: {e}")
        handle_exception(e)

@app.post("/logout")
async def logout(username: str = Form(...)):
    sessions.pop(username, None)
    sessions.pop(username.strip(), None)
    sessions.pop(username.strip().upper(), None)
    sessions.pop(username.strip().lower(), None)
    return {"status": "success"}


# ── Session cookies (used by WebView) ────────────────────────────────────────
@app.get("/session-cookies")
async def session_cookies(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        cookies = [{"name": n, "value": v} for n, v in session.client.cookies.items()]
        return {"cookies": cookies}
    except Exception as e:
        handle_exception(e)

# Alias used by some older Flutter code
@app.get("/cookies")
async def cookies(username: str):
    return await session_cookies(username)


# ── Semesters ────────────────────────────────────────────────────────────────
@app.get("/semesters")
async def semesters(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"semesters": await session.get_semesters()}
    except Exception as e:
        handle_exception(e)


# ── Timetable ────────────────────────────────────────────────────────────────
@app.get("/timetable")
async def timetable(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"timetable": await session.get_timetable(semester_id)}
    except Exception as e:
        handle_exception(e)


# ── Attendance ───────────────────────────────────────────────────────────────
@app.get("/attendance")
async def attendance(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        result = await session.get_attendance(semester_id)
        # result is now a dict: {"attendance": [...], "has_capstone": bool}
        return result
    except Exception as e:
        handle_exception(e)

@app.get("/attendance/detail")
async def attendance_detail(username: str, semester_id: str, course_id: str, course_type: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"details": await session.get_attendance_detail(semester_id, course_id, course_type)}
    except Exception as e:
        handle_exception(e)

@app.get("/attendance/capstone")
async def capstone_attendance(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"capstone": await session.get_capstone_attendance(semester_id)}
    except Exception as e:
        handle_exception(e)

@app.get("/attendance/capstone/debug")
async def capstone_debug(username: str, semester_id: Optional[str] = None):
    """Debug endpoint: returns the raw HTML from VTOP attendance page around the capstone button."""
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return await session.debug_capstone_html(semester_id)
    except Exception as e:
        handle_exception(e)


# ── Marks ────────────────────────────────────────────────────────────────────
@app.get("/marks")
async def marks(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"marks": await session.get_marks(semester_id)}
    except Exception as e:
        handle_exception(e)


# ── Grades ───────────────────────────────────────────────────────────────────
@app.get("/grades")
async def grades(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        data = await session.get_grades()
        # get_grades() returns dict: {courses: [...], cgpa: "...", credits_registered: "...", credits_earned: "..."}
        if isinstance(data, dict):
            return {"grades": data}
        # Fallback if it returns a plain list (shouldn't happen)
        return {"grades": {"courses": data, "cgpa": "N/A", "credits_registered": "N/A", "credits_earned": "N/A"}}
    except Exception as e:
        handle_exception(e)


# ── Exam ─────────────────────────────────────────────────────────────────────
@app.get("/exam-types")
async def exam_types(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"exam_types": await session.get_exam_types(semester_id)}
    except Exception as e:
        handle_exception(e)

@app.get("/exam-schedule")
async def exam_schedule(username: str, semester_id: Optional[str] = None, exam_type: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"exam_schedule": await session.get_exam_schedule(semester_id, exam_type)}
    except Exception as e:
        handle_exception(e)


# ── Profile ──────────────────────────────────────────────────────────────────
@app.get("/profile")
async def profile(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"profile": await session.get_profile()}
    except Exception as e:
        handle_exception(e)

@app.get("/cgpa")
async def cgpa(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"cgpa": await session.get_cgpa()}
    except Exception as e:
        handle_exception(e)

@app.get("/mentor")
async def mentor(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        profile_data = await session.get_profile()
        mentor_val = profile_data.get("mentor", "") if isinstance(profile_data, dict) else ""
        return {"mentor": mentor_val}
    except Exception as e:
        handle_exception(e)


# ── Curriculum ───────────────────────────────────────────────────────────────
@app.get("/curriculum")
async def curriculum(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"curriculum": await session.get_curriculum()}
    except Exception as e:
        handle_exception(e)


# ── Faculty ──────────────────────────────────────────────────────────────────
@app.get("/faculty")
async def faculty(username: str, search_term: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"faculty": await session.get_faculty_details(search_term or "")}
    except Exception as e:
        handle_exception(e)

@app.get("/faculty/details")
async def faculty_details(username: str, emp_id: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"details": await session.get_faculty_data(emp_id)}
    except Exception as e:
        handle_exception(e)


# ── Digital Assignments ──────────────────────────────────────────────────────
@app.get("/digital-assignments")
async def digital_assignments(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"digital_assignments": await session.get_digital_assignments(semester_id)}
    except Exception as e:
        handle_exception(e)


# ── Outing ───────────────────────────────────────────────────────────────────
def is_outing_success(msg: str) -> bool:
    """Determine if VTOP response indicates true success."""
    if not msg:
        return False
    msg_clean = msg.strip().lower()
    # Explicit failure indicators mean failed (checked BEFORE 'applied'/'booked')
    failure_markers = (
        "error",
        "failed",
        "unable to",
        "rejected",
        "did not accept",
        "not accept",
        "cannot",
        "can't",
        "not allowed",
        "not eligible",
        "already",
        "closed",
        "expired",
        "invalid",
        "missing",
        "day scholar",
        "not a hosteller",
        "check outing history",
        "verify your details",
        "please try again",
    )
    if msg_clean.startswith("error") or any(marker in msg_clean for marker in failure_markers):
        return False
    # Explicit success indicators
    return any(kw in msg_clean for kw in ("success", "successfully", "applied", "saved", "deleted", "booked", "confirmed", "submitted"))

def _format_outing_result(msg: str) -> dict:
    status = "success" if is_outing_success(msg) else "failed"
    clean_msg = re.sub(r"^Error\s*:\s*", "", msg or "", flags=re.IGNORECASE).strip() if status == "failed" else msg
    return {"status": status, "message": clean_msg}

@app.get("/outing")
async def outing(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"outing": await session.get_outing_status()}
    except Exception as e:
        handle_exception(e)

@app.get("/outing/weekend")
async def outing_weekend(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"outing": await session.get_weekend_outing_status()}
    except Exception as e:
        handle_exception(e)

@app.post("/outing/apply/general")
async def outing_apply_general(
    username: str = Form(...), place: str = Form(...), purpose: str = Form(...),
    outDate: str = Form(...), outTime: str = Form(...),
    inDate: str = Form(...), inTime: str = Form(...)
):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        msg = await session.apply_general_outing(place, purpose, outDate, outTime, inDate, inTime)
        return _format_outing_result(msg)
    except Exception as e:
        handle_exception(e)

@app.post("/outing/apply/weekend")
async def outing_apply_weekend(
    username: str = Form(...), place: str = Form(...), purpose: str = Form(...),
    outDate: str = Form(...), outTime: str = Form(...), contact: str = Form(...)
):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        msg = await session.apply_weekend_outing(place, purpose, outDate, outTime, contact)
        return _format_outing_result(msg)
    except Exception as e:
        handle_exception(e)

@app.post("/outing/delete/general")
async def outing_delete_general(username: str = Form(...), leaveId: str = Form(...)):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        msg = await session.delete_general_outing(leaveId)
        return _format_outing_result(msg)
    except Exception as e:
        handle_exception(e)

@app.post("/outing/delete/weekend")
async def outing_delete_weekend(username: str = Form(...), bookingId: str = Form(...)):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        msg = await session.delete_weekend_outing(bookingId)
        return _format_outing_result(msg)
    except Exception as e:
        handle_exception(e)


# ── Outing PDFs ──────────────────────────────────────────────────────────────
@app.get("/outing/pdf/general")
async def outing_pdf_general(username: str, leave_id: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        pdf_bytes = await session.get_general_outing_pdf(leave_id)
        return Response(content=pdf_bytes, media_type="application/pdf")
    except Exception as e:
        handle_exception(e)

@app.get("/outing/pdf/weekend")
async def outing_pdf_weekend(username: str, booking_id: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        pdf_bytes = await session.get_weekend_outing_pdf(booking_id)
        return Response(content=pdf_bytes, media_type="application/pdf")
    except Exception as e:
        handle_exception(e)


# ── Payments ─────────────────────────────────────────────────────────────────
@app.get("/payments")
async def payments(username: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"payments": await session.get_payment_history()}
    except Exception as e:
        handle_exception(e)

@app.get("/payments/receipt")
async def payment_receipt(username: str, receipt_id: str):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        data = await session.get_payment_receipt_details(receipt_id)
        if isinstance(data, dict) and "error" in data:
            handle_exception(Exception(data["error"]))
        return data
    except Exception as e:
        handle_exception(e)


# ── Courses ──────────────────────────────────────────────────────────────────
@app.get("/courses")
async def courses(username: str, semester_id: Optional[str] = None):
    session = get_session(username)
    if not session:
        raise HTTPException(status_code=401, detail="Not logged in")
    try:
        return {"courses": await session.get_courses(semester_id)}
    except Exception as e:
        handle_exception(e)


# ── App Version / Updates ───────────────────────────────────────────────────
@app.get("/app/version")
@app.get("/app/update")
async def app_version():
    import os
    import json
    root_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    version_file = os.path.join(root_dir, "version.json")
    if os.path.exists(version_file):
        try:
            with open(version_file, "r", encoding="utf-8") as f:
                return json.load(f)
        except Exception:
            pass
    return {
        "version": "1.1.4",
        "versionCode": 15,
        "title": "Version 1.1.4 - VTOP Login Lock False-Positive Fix & WebView Auth Fix",
        "notes": "• Fixed False 'Account Locked' Login Error: Prevented VTOP's updated inline OTP JavaScript from triggering false account-lock failures on valid logins, captcha retries, or changed passwords\n• Improved Captcha & Session Retry Handling: Separated Google reCAPTCHA refreshes from login attempts so sessions never abort early\n• WebView Auth Reliability: Updated native WebView login HTML parsing to ignore script strings and handle new VTOP error formats\n• VTOP Text & Symbol OTP Support: Full support for mixed-case, special-character OTPs with 1-tap Paste Code, Copy & Clear",
        "apkUrl": "https://github.com/AbhiLohar/vitap-backend/releases/download/v1.1.4/app-release.apk",
        "releaseUrl": "https://github.com/AbhiLohar/vitap-backend/releases/tag/v1.1.4",
        "publishedAt": "2026-12-07T18:00:00Z"
    }


@app.get("/app/download")
async def app_download():
    """Redirects directly to the latest APK download asset."""
    from fastapi.responses import RedirectResponse
    apk_url = "https://github.com/AbhiLohar/vitap-backend/releases/latest/download/app-release.apk"
    import os
    import json
    root_dir = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    version_file = os.path.join(root_dir, "version.json")
    if os.path.exists(version_file):
        try:
            with open(version_file, "r", encoding="utf-8") as f:
                data = json.load(f)
                if data.get("apkUrl"):
                    apk_url = data["apkUrl"]
        except Exception:
            pass
    return RedirectResponse(url=apk_url, status_code=302)


if __name__ == "__main__":
    uvicorn.run("main:app", host="0.0.0.0", port=8000, reload=True)